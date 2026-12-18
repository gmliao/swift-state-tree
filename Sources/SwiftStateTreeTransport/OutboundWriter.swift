// Sources/SwiftStateTreeTransport/OutboundWriter.swift
//
// One ordered outbound FIFO per TransportAdapter (#60).

import Foundation
import Logging
import SwiftStateTree

/// One frame for one session of a land.
///
/// Outbound frames only ever address a single session, so a frame cannot reach sessions of
/// another land on a shared transport (#84). Group targets (`.all`, `.player`, `.client`) are
/// expanded by the adapter, from its own membership, before frames are enqueued.
public struct SessionFrame: Sendable {
    public let data: Data
    public let sessionID: SessionID
    /// The transport connection this frame was produced for (see
    /// `WebSocketTransport.connectionGeneration(for:)`). The transport drops the frame when the
    /// session's current connection has a different generation, so frames meant for an ended
    /// connection never reach a later connection that reuses the `SessionID`. `nil`: not checked.
    public let connectionGeneration: UInt64?
    /// The frame type `data` goes out in: the kind of the encoder that produced it.
    public let kind: WebSocketFrameKind

    /// `kind` defaults to `.binary`, the type every frame had before frames carried one.
    public init(data: Data, sessionID: SessionID, connectionGeneration: UInt64?, kind: WebSocketFrameKind = .binary) {
        self.data = data
        self.sessionID = sessionID
        self.connectionGeneration = connectionGeneration
        self.kind = kind
    }
}

/// Outcome of `OutboundWriter.enqueue`.
enum OutboundEnqueueResult: Equatable {
    case accepted
    /// Dropped: the backlog was over its byte ceiling. The caller must disconnect the sessions
    /// the element addressed; their clients rejoin and get a fresh firstSync.
    case droppedOverCeiling
    /// Dropped: the writer was finished (teardown).
    case droppedAfterFinish
}

/// Backlog of an `OutboundWriter`, for tests and diagnostics.
public struct OutboundBacklog: Sendable, Equatable {
    /// Elements enqueued but not yet handed to the transport.
    public let elements: Int
    /// Bytes of those elements.
    public let bytes: Int
    /// Elements dropped because the backlog was over its byte ceiling.
    public let dropped: Int
    /// Elements dropped because they were enqueued after `finish`.
    public let droppedAfterFinish: Int
    /// Queued elements that are a sync cycle's frames (a subset of `elements`).
    public let syncCycleElements: Int

    public init(elements: Int, bytes: Int, dropped: Int, droppedAfterFinish: Int, syncCycleElements: Int = 0) {
        self.elements = elements
        self.bytes = bytes
        self.dropped = dropped
        self.droppedAfterFinish = droppedAfterFinish
        self.syncCycleElements = syncCycleElements
    }
}

enum OutboundElement: Sendable {
    /// Close only after every frame has reached the transport queue.
    case send(frames: [SessionFrame], isSyncCycle: Bool, closingSessions: [ClosingSession])
    case mapping(SessionID, PlayerID, UInt64?)
    case barrierForHarness(@Sendable () async -> Void)
}

/// A session a writer element closes behind its frames, the connection it means (nil: any),
/// and what it is closed with (a superseded session's 4017, #909).
struct ClosingSession: Sendable, Equatable {
    let sessionID: SessionID
    let generation: UInt64?
    var close: SessionClose = .normal
}

/// Lock-protected counters shared by the writer and its consumer task (which must not retain
/// the writer: the writer finishes its stream on deinit).
private final class OutboundWriterCounters: @unchecked Sendable {
    let lock = NSLock()
    var elements = 0
    /// Queued elements that carry frames (a subset of `elements`): a close-only element
    /// (`enqueueClose`) carries none, so it doesn't take the empty-backlog allowance away (#909).
    var frameElements = 0
    var closeOnlyElements = 0
    var bytes = 0
    var dropped = 0
    var droppedAfterFinish = 0
    var syncCycleElements = 0
    var lastCeilingLogAt: ContinuousClock.Instant?
    /// Waiters for `syncCycleElements == 0` (see `OutboundWriter.waitForSyncCycleDrain`), by
    /// waiter ID, so a cancelled wait removes its own.
    var syncCycleDrainWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    var nextSyncCycleDrainWaiterID = 0
    /// Tests only: called after a sync-cycle drain wait registered, outside the lock.
    var onSyncCycleDrainWaitRegisteredForTesting: (@Sendable () -> Void)?
    /// Waiters for `elements == 0` (see `OutboundWriter.waitForIdle`), by waiter ID, so a
    /// cancelled wait removes its own.
    var idleWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    var nextIdleWaiterID = 0
    /// Tests only: called after an idle wait registered, outside the lock.
    var onIdleWaitRegisteredForTesting: (@Sendable () -> Void)?
    /// Set when the consumer task ended; later waits return at once.
    var consumerEnded = false

    func sent(bytes sentBytes: Int, isSyncCycle: Bool, carriesFrames: Bool, closeOnly: Bool = false) {
        lock.lock()
        elements -= 1
        if carriesFrames { frameElements -= 1 }
        if closeOnly { closeOnlyElements -= 1 }
        bytes -= sentBytes
        var waiters: [CheckedContinuation<Void, Never>] = []
        if elements == 0, !idleWaiters.isEmpty {
            waiters = Array(idleWaiters.values) // unordered: concurrent-order-not-observable
            idleWaiters = [:]
        }
        // After `releaseWaiters` the count was settled to 0: a send that returns late from a
        // consumer teardown gave up on must not take it below 0.
        if isSyncCycle, !consumerEnded {
            syncCycleElements -= 1
            if syncCycleElements == 0 {
                waiters += syncCycleDrainWaiters.values // unordered: concurrent-order-not-observable
                syncCycleDrainWaiters = [:]
            }
        }
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    /// Resumes every waiter: the consumer ended, or teardown gave up on it, so nothing more
    /// will drain. Elements it did not send no longer count as pending sync cycles.
    func releaseWaiters() {
        lock.lock()
        consumerEnded = true
        syncCycleElements = 0
        var waiters = Array(syncCycleDrainWaiters.values) // unordered: concurrent-order-not-observable
        syncCycleDrainWaiters = [:]
        if !idleWaiters.isEmpty {
            waiters += idleWaiters.values // unordered: concurrent-order-not-observable
            idleWaiters = [:]
        }
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    var backlog: OutboundBacklog {
        lock.lock()
        defer { lock.unlock() }
        return OutboundBacklog(
            elements: elements,
            bytes: bytes,
            dropped: dropped,
            droppedAfterFinish: droppedAfterFinish,
            syncCycleElements: syncCycleElements
        )
    }
}

/// The ordered outbound FIFO of one `TransportAdapter`.
///
/// Contract: every frame the adapter sends to a session of its land after the session joins goes
/// through `enqueue`, in the order the adapter issues it, and reaches the transport in that order.
/// `enqueue` is synchronous, so a sync cycle never awaits a send. One consumer task hands each
/// element to `Transport.sendSessionFrames` and awaits it before taking the next.
///
/// The backlog is bounded by `maxBytes`: an element that would push it over is dropped, counted
/// and logged, and `enqueue` returns `.droppedOverCeiling` so the adapter disconnects the
/// sessions it addressed (a dropped frame must never leave a client silently on wrong state).
/// An element larger than the whole ceiling is still accepted when the backlog holds no frames
/// (only close-only elements, or nothing), so a single large frame cannot wedge a land.
///
/// The ceiling measures only the writer→transport handoff. `WebSocketTransport.sendSessionFrames`
/// yields into each session's own stream and returns, so socket backpressure from a slow client
/// never reaches this backlog: it is not a slow-client memory bound. That policy is #61.
final class OutboundWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<OutboundElement>.Continuation?
    private let consumer: Task<Void, Never>
    private let counters: OutboundWriterCounters

    /// Elements enqueued and not yet handed to the transport (`AdapterTestPort`'s settle reads it).
    var queuedElements: Int { counters.lock.withLock { counters.elements } }
    private let maxBytes: Int
    private let logger: Logger
    private static let ceilingLogInterval: Duration = .seconds(2)

    /// - Parameters:
    ///   - transport: Destination. The consumer captures the transport, the stream and the
    ///     counters only, never the adapter.
    ///   - maxBytes: Ceiling for the queued bytes.
    ///   - onSent: Called by the consumer after each element was handed to the transport, with
    ///     the time from dequeue to return and the number of frames (profiling).
    init(
        transport: any Transport,
        maxBytes: Int,
        mappingHolds: AdapterHoldBox? = nil,
        logger: Logger,
        onSent: (@Sendable (Duration, Int) -> Void)? = nil
    ) {
        self.maxBytes = max(1, maxBytes)
        self.logger = logger
        let (stream, continuation) = AsyncStream<OutboundElement>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        let counters = OutboundWriterCounters()
        self.counters = counters
        self.consumer = Task {
            for await element in stream {
                if Task.isCancelled { break }
                switch element {
                case let .barrierForHarness(hold):
                    await hold()
                case let .mapping(session, player, generation):
                    await mappingHolds?.at(.registrationBound)
                    if let socket = transport as? WebSocketTransport {
                        _ = await socket.registerSession(session, for: player, connectionGeneration: generation)
                    } else if let sink = transport as? any AdapterHarnessMappingSink {
                        await sink.recordMapping(session, player: player, generation: generation)
                    }
                    counters.sent(bytes: 0, isSyncCycle: false, carriesFrames: false)
                case let .send(frames, isSyncCycle, closingSessions):
                    let start = ContinuousClock.now
                    if !frames.isEmpty { await transport.sendSessionFrames(frames) }
                    for closing in closingSessions {
                        await transport.closeSessionAfterQueuedFrames(
                            closing.sessionID, generation: closing.generation, with: closing.close
                        )
                    }
                    onSent?(ContinuousClock.now - start, frames.count)
                    counters.sent(
                        bytes: frames.reduce(0) { $0 + $1.data.count }, isSyncCycle: isSyncCycle,
                        carriesFrames: !frames.isEmpty, closeOnly: frames.isEmpty
                    )
                }
            }
            counters.releaseWaiters()
        }
    }

    deinit {
        continuation?.finish()
    }

    /// Enqueues one element (frames in send order). Synchronous. `isSyncCycle` marks a sync
    /// cycle's frames, counted in `OutboundBacklog.syncCycleElements` (sync back-pressure).
    /// `log` gets the ceiling's error line after the writer's lock is released: a log handler is
    /// the server's code, and the adapter holds it until its sync commit ends (#1105).
    @discardableResult
    func enqueue(
        _ frames: [SessionFrame], isSyncCycle: Bool = false, closingSessions: [ClosingSession] = [],
        log: (@escaping () -> Void) -> Void = { $0() }
    ) -> OutboundEnqueueResult {
        guard !frames.isEmpty else { return .accepted }
        var ceilingLine: (() -> Void)?
        let result = enqueueLocked(frames, isSyncCycle: isSyncCycle, closingSessions: closingSessions, ceilingLine: &ceilingLine)
        if let ceilingLine { log(ceilingLine) }
        return result
    }

    private func enqueueLocked(
        _ frames: [SessionFrame], isSyncCycle: Bool, closingSessions: [ClosingSession], ceilingLine: inout (() -> Void)?
    ) -> OutboundEnqueueResult {
        let bytes = frames.reduce(0) { $0 + $1.data.count }

        lock.lock()
        defer { lock.unlock() }
        guard let continuation else {
            counters.lock.lock()
            counters.droppedAfterFinish += 1
            counters.lock.unlock()
            return .droppedAfterFinish
        }
        counters.lock.lock()
        // The allowance for an empty backlog counts only elements with frames: a queued
        // close-only element holds no bytes (#909).
        if counters.frameElements > 0, counters.bytes + bytes > maxBytes {
            counters.dropped += 1
            let now = ContinuousClock.now
            let shouldLog = counters.lastCeilingLogAt.map { now - $0 >= Self.ceilingLogInterval } ?? true
            if shouldLog { counters.lastCeilingLogAt = now }
            let snapshot = (counters.elements, counters.bytes, counters.dropped)
            counters.lock.unlock()
            if shouldLog {
                let logger = self.logger, maxBytes = self.maxBytes
                ceilingLine = {
                    logger.error("Outbound writer backlog over its ceiling; dropping frames and disconnecting their sessions", metadata: [
                        "queuedElements": .stringConvertible(snapshot.0),
                        "queuedBytes": .stringConvertible(snapshot.1),
                        "maxBytes": .stringConvertible(maxBytes),
                        "droppedTotal": .stringConvertible(snapshot.2),
                    ])
                }
            }
            return .droppedOverCeiling
        }
        counters.elements += 1
        counters.frameElements += 1
        counters.bytes += bytes
        if isSyncCycle { counters.syncCycleElements += 1 }
        counters.lock.unlock()
        continuation.yield(.send(frames: frames, isSyncCycle: isSyncCycle, closingSessions: closingSessions))
        return .accepted
    }

    /// Enqueues a close-only element: each session is closed behind every element enqueued
    /// before it (`Transport.closeSessionAfterQueuedFrames`), so the close can't overtake a frame
    /// already queued for it (#909). Synchronous. It carries no bytes, so the ceiling never
    /// refuses it, and it isn't a sync cycle, so sync back-pressure doesn't count it. Refused
    /// only after `finish`: the caller then closes another way.
    @discardableResult
    func enqueueClose(_ closingSessions: [ClosingSession]) -> OutboundEnqueueResult {
        guard !closingSessions.isEmpty else { return .accepted }
        return enqueueControl(.send(frames: [], isSyncCycle: false, closingSessions: closingSessions))
    }

    @discardableResult
    func enqueueMapping(_ session: SessionID, for player: PlayerID, generation: UInt64?) -> OutboundEnqueueResult {
        enqueueControl(.mapping(session, player, generation))
    }

    func barrierForHarness(_ hold: @escaping @Sendable () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        continuation?.yield(.barrierForHarness(hold))
    }

    private func enqueueControl(_ element: OutboundElement) -> OutboundEnqueueResult {
        lock.lock()
        defer { lock.unlock() }
        guard let continuation else {
            counters.lock.lock()
            counters.droppedAfterFinish += 1
            counters.lock.unlock()
            return .droppedAfterFinish
        }
        counters.lock.lock()
        counters.elements += 1
        if case .send = element { counters.closeOnlyElements += 1 }
        counters.lock.unlock()
        continuation.yield(element)
        return .accepted
    }

    /// Queued close-only elements (`enqueueClose`), not yet handed to the transport (tests).
    var closeOnlyElements: Int {
        counters.lock.lock()
        defer { counters.lock.unlock() }
        return counters.closeOnlyElements
    }

    var backlog: OutboundBacklog {
        counters.backlog
    }

    /// Whether `finish(timeout:)` was called: later frames are dropped, so no sync cycle needs
    /// to wait for the writer any more.
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return continuation == nil
    }

    /// Returns once no sync cycle element is queued (at once when none is), when the consumer
    /// has ended, or when the waiting task is cancelled (the debug settle bounds it with its
    /// deadline, #546 L2d-1). Registration and cancellation follow `waitForIdle`'s rule: the
    /// wait registers only if its task isn't cancelled, checked under the lock that registers
    /// it, and the cancellation handler only removes a registered waiter.
    func waitForSyncCycleDrain() async {
        let counters = counters
        let id: Int = counters.lock.withLock {
            defer { counters.nextSyncCycleDrainWaiterID += 1 }
            return counters.nextSyncCycleDrainWaiterID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                counters.lock.lock()
                if counters.syncCycleElements == 0 || counters.consumerEnded || Task.isCancelled {
                    counters.lock.unlock()
                    waiter.resume()
                    return
                }
                counters.syncCycleDrainWaiters[id] = waiter
                let onRegistered = counters.onSyncCycleDrainWaitRegisteredForTesting
                counters.lock.unlock()
                onRegistered?()
            }
        } onCancel: {
            let waiter = counters.lock.withLock { counters.syncCycleDrainWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    /// Tests only: `hook` runs each time a sync-cycle drain wait registers, after the lock is
    /// released, so a test can wait for the registration instead of polling for it.
    func setOnSyncCycleDrainWaitRegisteredForTesting(_ hook: (@Sendable () -> Void)?) {
        counters.lock.withLock { counters.onSyncCycleDrainWaitRegisteredForTesting = hook }
    }

    /// Tests only: the sync-cycle drain waits' bookkeeping entries the writer still holds.
    var syncCycleDrainWaitEntriesForTesting: Int {
        counters.lock.withLock { counters.syncCycleDrainWaiters.count }
    }

    /// Tests only: returns once every queued element was handed to the transport (at once when
    /// none is queued), when the consumer has ended, or when the waiting task is cancelled (so
    /// `withinHangBound` can end it). Event-driven: the consumer resumes it when the count
    /// reaches 0, so a test waits on the send, not on a clock.
    ///
    /// The wait registers only if its task isn't cancelled, checked under the lock that
    /// registers it. The task's cancelled flag is set before its cancellation handler runs, so
    /// either the registration sees the flag, or the handler finds the registered waiter and
    /// removes it. The handler never records anything, so nothing is left behind.
    func waitForIdle() async {
        let counters = counters
        let id: Int = counters.lock.withLock {
            defer { counters.nextIdleWaiterID += 1 }
            return counters.nextIdleWaiterID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                counters.lock.lock()
                if counters.elements == 0 || counters.consumerEnded || Task.isCancelled {
                    counters.lock.unlock()
                    waiter.resume()
                    return
                }
                counters.idleWaiters[id] = waiter
                let onRegistered = counters.onIdleWaitRegisteredForTesting
                counters.lock.unlock()
                onRegistered?()
            }
        } onCancel: {
            let waiter = counters.lock.withLock { counters.idleWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    /// Tests only: `hook` runs each time an idle wait registers, after the lock is released, so a
    /// test can wait for the registration instead of polling for it.
    func setOnIdleWaitRegisteredForTesting(_ hook: (@Sendable () -> Void)?) {
        counters.lock.withLock { counters.onIdleWaitRegisteredForTesting = hook }
    }

    /// Tests only: the idle waits' bookkeeping entries the writer still holds.
    var idleWaitEntriesForTesting: Int {
        counters.lock.withLock { counters.idleWaiters.count }
    }

    /// Removes the continuation, so later `enqueue` calls are dropped.
    private func takeContinuation() -> AsyncStream<OutboundElement>.Continuation? {
        lock.lock()
        defer { lock.unlock() }
        let continuation = self.continuation
        self.continuation = nil
        return continuation
    }

    /// The last `finish`'s timeout Task (tests: cancelled once the drain won, #110).
    private let finishTimer = OutboundTimerBox()
    var finishTimerForTesting: Task<Void, Never>? { finishTimer.task }

    /// Stops accepting frames, lets the consumer hand the queued ones to the transport and waits
    /// for that up to `timeout`. Returns within about `timeout` even when the transport never
    /// returns: the wait races the consumer against a deadline in unstructured tasks (a task
    /// group would have to join the consumer), then cancels the consumer and logs what is left.
    /// Returns whether the backlog drained.
    @discardableResult
    func finish(timeout: Duration) async -> Bool {
        takeContinuation()?.finish()

        let consumer = self.consumer
        let timer = OutboundTimerBox()
        let drained = await withCheckedContinuation { (result: CheckedContinuation<Bool, Never>) in
            let once = OutboundResumeOnce(result)
            Task {
                await consumer.value
                once.resume(true)
            }
            timer.task = Task {
                try? await safeTaskSleep(for: timeout)
                once.resume(false)
            }
        }
        // The drain won: its timeout's sleep goes now, not after the timeout (#110). Without
        // this, every teardown left a sleeper that woke `timeout` later, aligned across lands.
        if drained { timer.task?.cancel() }
        finishTimer.task = timer.task
        if !drained {
            consumer.cancel()
            let backlog = counters.backlog
            // The consumer may stay suspended in the transport: release drain waiters now.
            counters.releaseWaiters()
            logger.warning("Outbound writer did not drain before teardown timeout; frames left unsent", metadata: [
                "queuedElements": .stringConvertible(backlog.elements),
                "queuedBytes": .stringConvertible(backlog.bytes),
            ])
        }
        return drained
    }
}

/// The finish's timeout Task, set inside the continuation's body and read after it.
final class OutboundTimerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Task<Void, Never>?
    var task: Task<Void, Never>? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Resumes a continuation once; later calls are ignored.
final class OutboundResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

/// Samples 1 in `every` calls (profiling of the writer's send latency).
final class OutboundSendSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    private let every: UInt64

    init(every: UInt64) {
        self.every = max(1, every)
    }

    func shouldSample() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count % every == 0
    }
}
