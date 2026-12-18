import Foundation
import Logging
import Synchronization
import SwiftStateTree

// MARK: - Per-Session Send Queue

/// One element of a session's send stream: a frame, the marker after which the session is
/// closed (`WebSocketTransport.closeSessionAfterQueuedFrames`), or a flush marker
/// (`WebSocketTransport.flushSessionQueues`), whose waiter resumes when the drain reaches it.
private enum SessionSendElement: Sendable {
    /// `counted`: the frame was counted in its queue's `pendingSends` when queued (a harness
    /// turned counting on), so the drain uncounts it after its send.
    case data(Data, WebSocketFrameKind, counted: Bool)
    case close
    case flush(UInt64)
}

/// A session queue's flush markers (`flushSessionQueues`). A marker is registered and yielded
/// first, then waited on; it is done when the drain reaches it, or when the drain is retired
/// (`endAll`), since markers left in the stream then are never read. A drain stuck in a send
/// keeps its task alive past its cancellation, so the retiring code calls `endAll` itself rather
/// than leaving it to the drain's exit.
private final class SessionFlushWaiters: @unchecked Sendable {
    private enum Entry {
        case pending
        case waiting(CheckedContinuation<Void, Never>)
    }

    private let lock = NSLock()
    private var entries: [UInt64: Entry] = [:]
    private var nextID: UInt64 = 0
    private var ended = false
    /// Tests: run once a waiter is parked on its pending marker (`wait` stored it).
    private var onParked: (@Sendable () -> Void)?

    /// Tests: `hook` runs each time a waiter parks on a pending marker.
    func setOnParked(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { onParked = hook }
    }

    /// A new pending marker's ID; nil once the queue is retired or its drain has ended.
    func register() -> UInt64? {
        lock.withLock {
            guard !ended else { return nil }
            let id = nextID
            nextID += 1
            entries[id] = .pending
            return id
        }
    }

    /// Marker `id` is done: its waiter, if it is waiting already, resumes.
    func resume(_ id: UInt64) {
        let entry = lock.withLock { entries.removeValue(forKey: id) }
        if case .waiting(let waiter) = entry {
            waiter.resume()
        }
    }

    /// Returns once marker `id` is done (at once if it is already).
    func wait(_ id: UInt64) async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let (stored, parked): (Bool, (@Sendable () -> Void)?) = lock.withLock {
                guard case .pending = entries[id] else { return (false, nil) }
                entries[id] = .waiting(waiter)
                return (true, onParked)
            }
            if !stored {
                waiter.resume()
            } else {
                parked?()
            }
        }
    }

    /// Markers registered and not yet done (tests).
    var pendingCount: Int {
        lock.withLock { entries.count }
    }

    /// Every marker is done, and later `register`s return nil. Idempotent.
    func endAll() {
        let all = lock.withLock {
            ended = true
            let all = Array(entries.values) // unordered: concurrent-order-not-observable
            entries.removeAll()
            return all
        }
        for case .waiting(let waiter) in all {
            waiter.resume()
        }
    }
}

/// How a session's send drain ended (tests, #663).
package enum SendDrainEnd: Sendable, Equatable {
    /// It reached the close marker and handed the marker's close off (a Task of its own).
    case closeMarker
    /// A send failed.
    case sendFailed
    /// The stream finished or the drain was cancelled (a disconnect, a close, a stop) before
    /// it reached a close marker: no marker close runs.
    case streamEnded
}

/// Where the drain records how it ended (tests, #663). Set once, by the drain.
private final class SendDrainEndRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var end: SendDrainEnd?

    func set(_ value: SendDrainEnd) {
        lock.withLock { if end == nil { end = value } }
    }

    var value: SendDrainEnd? {
        lock.withLock { end }
    }
}

/// Frames a session's queue holds and its drain hasn't finished sending (a harness's settle reads
/// it, #1640 F2): counted at the yield, uncounted after the send, zeroed when the drain ends,
/// since nothing still buffered is sent after that. Only while the transport counts
/// (`countPendingSendsForHarness`); production never takes its lock.
private final class SessionPendingSends: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    func done() { lock.withLock { count = max(0, count - 1) } }
    func clear() { lock.withLock { count = 0 } }
    var value: Int { lock.withLock { count } }
}

/// Per-session send queue: enqueue returns immediately; a drain Task sends to the connection.
private struct SessionSendQueue: Sendable {
    let connection: WebSocketConnection
    /// Connection generation (see `WebSocketTransport.connectionGeneration(for:)`).
    var generation: UInt64 = 0
    let continuation: AsyncStream<SessionSendElement>.Continuation
    let drainTask: Task<Void, Never>
    fileprivate let flushWaiters: SessionFlushWaiters
    /// How the drain ended, once it has (tests).
    fileprivate let drainEnd: SendDrainEndRecord
    /// Frames yielded and not yet sent.
    fileprivate let pendingSends: SessionPendingSends
    /// A close marker was yielded: later frames are dropped and counted
    /// (`framesDroppedAfterCloseMarker`), never sent after the marker.
    var closeMarkerYielded = false
    /// The close the drain sends when it reaches the close marker
    /// (`closeSessionAfterQueuedFrames(_:with:)`).
    var markerClose: SessionClose = .normal

    /// - Parameter onCloseMarker: Run by the drain when it reaches a close marker, after every
    ///   frame queued before it was handed to the connection.
    static func create(
        sessionID: SessionID,
        connection: WebSocketConnection,
        logger: Logger,
        onCloseMarker: @escaping @Sendable () async -> Void
    ) -> Self {
        var continuation: AsyncStream<SessionSendElement>.Continuation!
        let stream = AsyncStream(SessionSendElement.self) { continuation = $0 }
        let flushWaiters = SessionFlushWaiters()
        let drainEnd = SendDrainEndRecord()
        let pendingSends = SessionPendingSends()
        let drainTask = Task {
            // However the drain ends, no flush marker behind it is read: release their waiters.
            // An end not recorded below is the stream's: finished or cancelled.
            defer {
                drainEnd.set(.streamEnded)
                flushWaiters.endAll()
                pendingSends.clear()
            }
            for await element in stream {
                // A cancelled drain still reads what the stream buffered (an `AsyncStream` hands
                // out buffered elements after `finish`). The at-once close cancels the drain, and
                // that cancel decides: nothing queued behind it goes out, and no close marker
                // behind it runs its close (#1603). A send already with the connection completes,
                // and so does one for an element taken just before the cancel; on NIO a send that
                // lands after the close is dropped (`sendOnLoop` checks `isClosed`), so that
                // element goes out before the close frame or not at all.
                if Task.isCancelled { break }
                let data: Data
                let kind: WebSocketFrameKind
                let countedSend: Bool
                switch element {
                case .data(let frame, let frameKind, let counted):
                    data = frame
                    kind = frameKind
                    countedSend = counted
                case .close:
                    await onCloseMarker()
                    drainEnd.set(.closeMarker)
                    return
                case .flush(let id):
                    flushWaiters.resume(id)
                    continue
                }
                defer { if countedSend { pendingSends.done() } }
                do {
                    try await connection.send(data, kind: kind)
                } catch {
                    if logger.logLevel <= .debug {
                        logger.debug("WS drain send failed (connection likely closed)", metadata: [
                            "session": .string(sessionID.rawValue),
                            "error": .string("\(error)"),
                        ])
                    }
                    // Ending the loop ends the task, which releases the stream: later yields
                    // return `.terminated` and are counted as dropped (#61).
                    drainEnd.set(.sendFailed)
                    break
                }
            }
        }
        return Self(connection: connection, continuation: continuation, drainTask: drainTask, flushWaiters: flushWaiters, drainEnd: drainEnd, pendingSends: pendingSends)
    }

    /// Yields a flush marker behind every frame queued so far and returns its ID, for
    /// `waitForFlush`; nil when the queue is retired or its drain has ended (nothing to wait for).
    func queueFlushMarker() -> UInt64? {
        guard let id = flushWaiters.register() else { return nil }
        // A drain that already ended on a failed send released the stream: the marker is done
        // (as `closeSessionAfterQueuedFrames` treats `.terminated`).
        if case .terminated = continuation.yield(.flush(id)) {
            flushWaiters.resume(id)
        }
        return id
    }

    /// Returns once the drain has reached marker `id`, or the queue was retired.
    func waitForFlush(_ id: UInt64) async {
        await flushWaiters.wait(id)
    }
}

/// A Transport implementation using WebSockets.
///
/// Uses per-session queues: Adapter enqueues and returns immediately; drain Tasks send to connections.
/// This is a base implementation that needs to be connected to a concrete WebSocket server
/// (e.g., Vapor, Hummingbird, or NIO).
public actor WebSocketTransport: Transport {
    public var delegate: TransportDelegate?

    private var sessionQueues: [SessionID: SessionSendQueue] = [:]
    private var sessionToClientID: [SessionID: ClientID] = [:]
    /// The routable player-to-session mappings, which a player-targeted send expands: only the
    /// active ones of `mappingRecords` (#546 B3-4 D2, MF6). A pair with only pending holds isn't
    /// routable.
    private var playerSessions: [PlayerID: Set<SessionID>] = [:]
    /// The liveness ledger (#1272, #546 B3-4 D1): each session's live connection generation,
    /// a lock-guarded mirror of `sessionQueues` that a bind reads without awaiting this actor
    /// (`isLiveConnection`). Written in the same segment as every write of `sessionQueues` that
    /// adds or removes a connection: the accept, the disconnect's removal, and `stop`.
    private let liveConnections = Mutex<[SessionID: UInt64]>([:])
    /// Who holds each player-to-session mapping (#1274, #546 B3-4 D2): the owner tokens of the
    /// calls that mapped it and haven't committed or undone (pending holds), and whether one
    /// committed (active). The record exists while it has a hold or is active; the routable
    /// mapping in `playerSessions` exists exactly while it is active. Dropped at every removal
    /// site of the session's connection.
    /// Keyed by session first, so a connection's removal drops its records in one lookup.
    private var mappingRecords: [SessionID: [PlayerID: MappingRecord]] = [:]
    /// The last owner token `mapSession` gave out; one counter per transport, never reused.
    private var lastMappingOwner: UInt64 = 0
    /// Commits that found their hold gone (`commitMapping` answered false): the connection's
    /// removal dropped the record after the bind read the ledger. Diagnostics.
    private(set) var lateMappingCommits = 0
    /// Mapping holds taken (`mapSession`), and holds settled once: committed or undone while
    /// outstanding (#546 B3-3d 1c-2a). Diagnostics: with no connection removed meanwhile, every
    /// hold taken is settled exactly once.
    private(set) var mappingHoldsTaken = 0
    private(set) var mappingHoldsSettled = 0
    /// Undos of a hold that wasn't outstanding: settled already, or dropped with its connection.
    /// A second settlement of one hold shows here, which the mapping itself can't show.
    private(set) var redundantMappingUndos = 0
    private var lastMissingSessionLogAt: [SessionID: Date] = [:]
    private var lastMissingPlayerLogAt: [PlayerID: Date] = [:]
    private let logger: Logger

    /// Generation of the most recent connection; each `handleConnection` takes the next one.
    private var lastConnectionGeneration: UInt64 = 0
    /// Sessions closed by `closeSession` whose server's own disconnect callback has not arrived
    /// yet; that callback must not notify the delegate a second time.
    private var serverClosedSessions: Set<SessionID> = []

    /// How long `closeSession` waits for the server's own disconnect callback before it logs
    /// the close as unconfirmed and forgets the session. A close with a grace waits that much
    /// longer (`serverCloseConfirmDeadline(for:)`).
    private(set) var serverCloseConfirmTimeout: Duration = .seconds(10)

    /// Override the close-confirmation timeout (tests).
    func setServerCloseConfirmTimeout(_ timeout: Duration) {
        serverCloseConfirmTimeout = timeout
    }

    /// Runs `expire` after `deadline`: in a Task after a sleep, or, in tests, whenever the test
    /// calls it, so the order against the disconnect callback is the test's.
    typealias ServerCloseExpiry = @Sendable (_ deadline: Duration, _ expire: @escaping @Sendable () async -> Void) -> Void
    /// A test's schedule (`setServerCloseExpiryForTesting`); nil: the default, a Task after a
    /// sleep, kept in `serverCloseExpiries` so a confirmed close cancels it.
    private var scheduleServerCloseExpiry: ServerCloseExpiry?
    /// The default schedule's expiry Task per server-closed session, until the close is confirmed
    /// (then cancelled, #110) or it expires.
    /// Each entry carries the token its Task was armed with: a late expiry removes or expires
    /// only its own entry, never a later close's (keyed state isn't removed by key alone from a
    /// Task that can outlive its instance).
    private var serverCloseExpiries: [SessionID: (token: UInt64, task: Task<Void, Never>)] = [:]
    private var nextServerCloseExpiryToken: UInt64 = 0
    /// Tests (#110): awaited by a default expiry Task after its sleep, before it hops back to
    /// expire, so a row can order a re-close between the two.
    private var serverCloseExpiryHold: (@Sendable () async -> Void)?
    func setServerCloseExpiryHoldForTesting(_ hold: (@Sendable () async -> Void)?) {
        serverCloseExpiryHold = hold
    }

    /// Tests: names each connection's `ClientID` by its connection generation (1 for the first
    /// connection this transport accepts, 2 for the next, ...), so a test that reconnects with the
    /// same `SessionID` still gets a distinct, stable ID per attempt (#555). nil: the random
    /// default.
    private var clientIDSupplierForTesting: (@Sendable (UInt64) -> ClientID)?

    package func setClientIDSupplierForTesting(_ supplier: (@Sendable (UInt64) -> ClientID)?) {
        clientIDSupplierForTesting = supplier
    }

    func setServerCloseExpiryForTesting(_ schedule: @escaping ServerCloseExpiry) {
        scheduleServerCloseExpiry = schedule
    }

    /// Tests (#110): the default schedule's expiry Task for `sessionID`, nil once confirmed or expired.
    func serverCloseExpiryForTesting(_ sessionID: SessionID) -> Task<Void, Never>? {
        serverCloseExpiries[sessionID]?.task
    }

    /// Server closes expired without their disconnect callback (tests).
    private(set) var unconfirmedServerClosesForTesting = 0

    /// How long `closeSession` waits for `close`'s disconnect callback: the confirm timeout plus
    /// the close's grace (#339). The channel stays open for the grace after the close frame is
    /// written, so a fixed timeout shorter than the grace would forget the session while its
    /// channel is still open, and its callback would then notify the delegate a second time.
    func serverCloseConfirmDeadline(for close: SessionClose) -> Duration {
        serverCloseConfirmTimeout + max(.zero, close.closeGrace ?? .zero)
    }

    private static let missingTargetLogIntervalSeconds: TimeInterval = 2.0
    private static let missingTargetLogMapSoftLimit: Int = 5000

    /// Always `nil`: the polling send queue was removed. Each `TransportAdapter` sends through its
    /// own ordered `OutboundWriter` (#60).
    @available(*, deprecated, message: "TransportAdapter sends through its own OutboundWriter; this is always nil")
    public nonisolated var transportSendQueue: (any TransportSendQueue)? { nil }

    /// - Parameters:
    ///   - logger: Optional logger. If nil, a default colored logger is created.
    ///   - drainIntervalMs: Ignored. It tuned the removed polling send queue; kept for source
    ///     compatibility.
    public init(logger: Logger? = nil, drainIntervalMs: Double = 0.2) {
        // Create logger with scope if not provided
        if let logger = logger {
            self.logger = logger.withScope("WebSocketTransport")
        } else {
            self.logger = createColoredLogger(
                loggerIdentifier: "com.swiftstatetree.websocket",
                scope: "WebSocketTransport"
            )
        }
        _ = drainIntervalMs
    }

    /// Set delegate from outside the actor.
    public func setDelegate(_ delegate: TransportDelegate?) {
        self.delegate = delegate
    }

    public func start() async throws {
        logger.info("WebSocketTransport started")
    }

    public func stop() async throws {
        await stop(closingWith: nil)
    }

    /// `stop()`, closing each connection still held with `close` (`nil`: the connection's
    /// default close). A server shutdown passes 1001 Going Away (#351), so a session its
    /// close-sessions step cut gets the same close as the others.
    ///
    /// After the closes it delivers each session's disconnect (#1460) and awaits the delegate's
    /// `onDisconnect`, with no bound: with the router as delegate that returns at once (its
    /// forward runs in a task); with an adapter as the direct delegate it waits for each
    /// session's leave, OnLeave included.
    package func stop(closingWith close: SessionClose?) async {
        // Stopped, and the send state detached, before the first await (#1215, #101): a
        // connection that arrives during the closes below is refused, not registered into maps
        // this stop has already walked. The client IDs stay until the closes are done: a
        // disconnect callback that a close delivers reports the ID its connect was given.
        isStopped = true
        // By session ID (#1580): the closes and the disconnects below run one after another, so
        // the map's per-process order would reach the wire and the delegate.
        let queues = sessionQueues.sorted { $0.key.rawValue < $1.key.rawValue }
        // Each session's disconnect is this stop's to deliver (#1460), with the client ID its
        // connect was given, as `closeSession` delivers it: marked server-closed in this segment,
        // so the connection's own callback after the close (the NIO handler's) is a no-op
        // instead of a second leave under the client "disconnected".
        let clientIDs = queues.map { ($0.key, sessionToClientID[$0.key] ?? ClientID("disconnected")) }
        serverClosedSessions.formUnion(queues.map(\.key))
        sessionQueues.removeAll()
        liveConnections.withLock { $0.removeAll() }
        playerSessions.removeAll()
        mappingRecords.removeAll()
        // Finish all continuations so drain tasks exit, then close connections
        for (_, queue) in queues {
            queue.continuation.finish()
            queue.drainTask.cancel()
            // A drain stuck in a send outlives its cancellation: release its flush waiters now.
            queue.flushWaiters.endAll()
            if let close {
                try? await queue.connection.close(with: close)
            } else {
                try? await queue.connection.close()
            }
        }
        // After the closes: the delegate's cleanup (the adapter's leave, the router's unbind)
        // runs for every session this stop removed. A host that destroyed the land first (the
        // NIO host's shutdown) finds no member, and the leave does nothing.
        for (sessionID, clientID) in clientIDs {
            await delegate?.onDisconnect(sessionID: sessionID, clientID: clientID)
        }
        sessionToClientID.removeAll()
        logger.info("WebSocketTransport stopped")
    }

    /// Frames yielded to a session queue whose stream has terminated (its drain task ended at a
    /// failed send): dropped, not buffered (#61). Diagnostics.
    private(set) var framesDroppedAfterSendFailure = 0

    /// Frames for a session whose close marker was already yielded: dropped, since the session
    /// closes at the marker. Diagnostics.
    public private(set) var framesDroppedAfterCloseMarker = 0

    /// Frames for a session the transport doesn't hold, and session frames stamped with an
    /// ended connection's generation: dropped. Diagnostics.
    private(set) var framesDroppedMissingSession = 0
    private(set) var framesDroppedStaleGeneration = 0

    /// `framesDroppedMissingSession` per session, kept only after
    /// `recordMissingSessionDropsBySessionForTesting()` (tests): the transport-wide count also
    /// counts frames for other sessions that a test ends on purpose (#259).
    private(set) var missingSessionDropsBySession: [SessionID: Int]?

    func recordMissingSessionDropsBySessionForTesting() {
        if missingSessionDropsBySession == nil { missingSessionDropsBySession = [:] }
    }

    private func countMissingSessionDrop(_ sessionID: SessionID) {
        framesDroppedMissingSession += 1
        missingSessionDropsBySession?[sessionID, default: 0] += 1
    }

    /// Connections rejected by `handleConnection` because their `SessionID` was still held.
    public private(set) var connectionsRejectedSessionIDInUse = 0

    /// Yields `data` to the session's stream; counts it when the stream is finished, or when the
    /// session's close marker is already queued.
    private func enqueue(_ data: Data, kind: WebSocketFrameKind, into queue: SessionSendQueue) {
        if queue.closeMarkerYielded {
            framesDroppedAfterCloseMarker += 1
            return
        }
        // One branch in production: the count is a harness's (#1640 F2).
        let counted = countsPendingSends
        if counted { queue.pendingSends.add() }
        if case .terminated = queue.continuation.yield(.data(data, kind, counted: counted)) {
            if counted { queue.pendingSends.done() }
            framesDroppedAfterSendFailure += 1
        }
    }

    /// The drain task of the session's current queue (tests).
    func sendQueueDrainTaskForTesting(_ sessionID: SessionID) -> Task<Void, Never>? {
        sessionQueues[sessionID]?.drainTask
    }

    /// Tests (#663): how the drain of the session's current queue ends. Take it while the queue
    /// exists (a close removes it); its value comes once the drain has ended. On `.closeMarker`
    /// the marker's close is a Task of its own that may still run (`setDelayedCloseForTesting`
    /// sees its `.didRun(.marker)`); on the other ends no marker close runs.
    package func drainEndForTesting(_ sessionID: SessionID) -> Task<SendDrainEnd, Never>? {
        guard let queue = sessionQueues[sessionID] else { return nil }
        let drainTask = queue.drainTask
        let drainEnd = queue.drainEnd
        return Task {
            await drainTask.value
            return drainEnd.value ?? .streamEnded
        }
    }

    /// Enqueue message and return. Drain Tasks send to connections asynchronously. The message
    /// goes out in a binary frame; `sendSessionFrames` takes each frame's type.
    public func send(_ message: Data, to target: EventTarget) {
        logOutgoing(message, target: target)

        switch target {
        case let .session(sessionID):
            guard let queue = sessionQueues[sessionID] else {
                countMissingSessionDrop(sessionID)
                logDropMissingSession(sessionID: sessionID, bytes: message.count)
                return
            }
            enqueue(message, kind: .binary, into: queue)

        case let .player(playerID):
            guard let sessionIDs = playerSessions[playerID] else {
                logDropMissingPlayer(playerID: playerID, bytes: message.count)
                return
            }
            for sessionID in sessionIDs {
                if let queue = sessionQueues[sessionID] { enqueue(message, kind: .binary, into: queue) }
            }

        case .broadcast:
            for queue in sessionQueues.values { // unordered: concurrent-order-not-observable
                enqueue(message, kind: .binary, into: queue)
            }

        case let .broadcastExcept(excludedSessionID):
            for (id, queue) in sessionQueues where id != excludedSessionID { // unordered: concurrent-order-not-observable
                enqueue(message, kind: .binary, into: queue)
            }
        }
    }

    /// Batch send: yields all messages in one actor call to reduce contention.
    public func sendBatch(_ updates: [(Data, EventTarget)]) async {
        dispatchBatch(updates)
    }

    /// Internal: dispatch batch to session queues. Used by sendBatch.
    private func dispatchBatch(_ updates: [(Data, EventTarget)]) {
        for (message, target) in updates {
            logOutgoing(message, target: target)
            switch target {
            case let .session(sessionID):
                if let queue = sessionQueues[sessionID] {
                    enqueue(message, kind: .binary, into: queue)
                } else {
                    logDropMissingSession(sessionID: sessionID, bytes: message.count)
                }
            case let .player(playerID):
                if let sessionIDs = playerSessions[playerID] {
                    for sessionID in sessionIDs {
                        if let queue = sessionQueues[sessionID] { enqueue(message, kind: .binary, into: queue) }
                    }
                } else {
                    logDropMissingPlayer(playerID: playerID, bytes: message.count)
                }
            case .broadcast:
                for queue in sessionQueues.values { // unordered: concurrent-order-not-observable
                    enqueue(message, kind: .binary, into: queue)
                }
            case let .broadcastExcept(excludedSessionID):
                for (id, queue) in sessionQueues where id != excludedSessionID { // unordered: concurrent-order-not-observable
                    enqueue(message, kind: .binary, into: queue)
                }
            }
        }
    }

    // MARK: - Connection Management (Called by the concrete server integration)

    /// Registers a new connection under `sessionID`, unless the transport still holds that ID.
    ///
    /// **One `SessionID` per connection.** Every per-session map here and in the router and
    /// adapter is keyed by `SessionID`, so callers must pass a fresh ID for every connection (the
    /// NIO server makes a new UUID per connection). An ID is held while its session is connected,
    /// while its `handleDisconnection` runs (the delegate's cleanup included), and while a
    /// server close waits for the server's own disconnect callback. A connection whose ID is held
    /// is rejected: closed at once, with no queue, no client ID and no `onConnect`. Reusing an ID
    /// after its session is fully gone is outside the contract and isn't detected; async work of
    /// the old session (a join wait, a drain, a keeper await) could then act on the new one.
    ///
    /// **After a rejection, the caller must not call `handleIncomingMessage` or
    /// `handleDisconnection` for that connection:** both are keyed by the ID, and would act on
    /// the session that holds it.
    @discardableResult
    public func handleConnection(sessionID: SessionID, connection: WebSocketConnection, authInfo: AuthenticatedInfo? = nil) async -> ConnectionAcceptance {
        if isStopped {
            logger.info("Connection rejected: the transport has stopped", metadata: [
                "session": .string(sessionID.rawValue),
            ])
            try? await connection.close(with: .goingAway)
            return .rejected(.transportStopped)
        }
        if isHeld(sessionID) {
            connectionsRejectedSessionIDInUse += 1
            logger.warning("Connection rejected: its SessionID is still in use", metadata: [
                "session": .string(sessionID.rawValue),
            ])
            try? await connection.close()
            return .rejected(.sessionIDInUse)
        }
        lastConnectionGeneration += 1
        let generation = lastConnectionGeneration
        var queue = SessionSendQueue.create(
            sessionID: sessionID,
            connection: connection,
            logger: logger,
            // In a Task of its own: `closeSession` cancels the drain task this runs on, and the
            // delegate's cleanup must not run in a cancelled task. Pinned to this connection:
            // the callback can outlive it.
            onCloseMarker: { [weak self] in Task { await self?.closeSessionAtMarker(sessionID, generation: generation) } }
        )
        queue.generation = generation
        sessionQueues[sessionID] = queue
        liveConnections.withLock { $0[sessionID] = generation }
        lastMissingSessionLogAt.removeValue(forKey: sessionID)
        // Generate short client ID (6 characters) for better identification. A test may name
        // it per connection attempt instead, so two runs give the same IDs.
        let clientID = clientIDSupplierForTesting?(generation) ?? ClientID(String(UUID().uuidString.prefix(6)))
        sessionToClientID[sessionID] = clientID
        await delegate?.onConnect(sessionID: sessionID, clientID: clientID, authInfo: authInfo)
        return .accepted
    }

    /// Set by `stop`, before its first await, and never cleared: a stopped transport refuses
    /// every later connection (#1215).
    private var isStopped = false

    /// Whether `sessionID` is held: connected, being disconnected, or closed by the server and
    /// waiting for its disconnect callback (see `handleConnection`).
    private func isHeld(_ sessionID: SessionID) -> Bool {
        sessionQueues[sessionID] != nil || closingSessions.contains(sessionID) || serverClosedSessions.contains(sessionID)
    }

    /// Sessions whose `handleDisconnection` is running: the queue may already be gone, but the
    /// delegate is still cleaning up, so the ID stays held.
    private var closingSessions: Set<SessionID> = []

    public func handleDisconnection(sessionID: SessionID) async {
        if sessionQueues[sessionID] == nil, serverClosedSessions.remove(sessionID) != nil {
            // Already handled by `closeSession`; this is the server's own callback for it. The
            // close is confirmed: its expiry goes now, not at its deadline (#110).
            serverCloseExpiries.removeValue(forKey: sessionID)?.task.cancel()
            return
        }
        closingSessions.insert(sessionID)
        defer { closingSessions.remove(sessionID) }
        if let queue = sessionQueues[sessionID] {
            queue.continuation.finish()
            queue.drainTask.cancel()
            // A drain stuck in a send outlives its cancellation: release its flush waiters now.
            queue.flushWaiters.endAll()
        }
        sessionQueues.removeValue(forKey: sessionID)
        liveConnections.withLock { _ = $0.removeValue(forKey: sessionID) }
        let clientID = sessionToClientID.removeValue(forKey: sessionID) ?? ClientID("disconnected")
        // Cleanup player mapping: every record of the session, pending or active, and the
        // routable index.
        mappingRecords.removeValue(forKey: sessionID)
        for (playerID, sessionIDs) in playerSessions { // unordered: per-session-bookkeeping
            if sessionIDs.contains(sessionID) {
                playerSessions[playerID]?.remove(sessionID)
                if playerSessions[playerID]?.isEmpty == true {
                    playerSessions.removeValue(forKey: playerID)
                }
            }
        }
        await delegate?.onDisconnect(sessionID: sessionID, clientID: clientID)
    }

    public func handleIncomingMessage(sessionID: SessionID, data: Data) async {
        logIncoming(data, from: sessionID)
        await delegate?.onMessage(data, from: sessionID)
    }

    /// `handleIncomingMessage(sessionID:data:)` for a message whose frame kind the connection
    /// knows: a delegate that conforms to `FrameKindTransportDelegate` gets the kind too.
    public func handleIncomingMessage(sessionID: SessionID, data: Data, kind: WebSocketFrameKind) async {
        guard let kindDelegate = delegate as? any FrameKindTransportDelegate else {
            await handleIncomingMessage(sessionID: sessionID, data: data)
            return
        }
        logIncoming(data, from: sessionID)
        await kindDelegate.onMessage(data, kind: kind, from: sessionID)
    }

    /// Maps a player to a session for `.player` targets, and returns the session's current
    /// connection generation. A session that is not connected (never was, or its disconnect
    /// cleanup already ran) is not mapped and gets `nil` (#549): the cleanup that would remove
    /// the mapping has passed, so the mapping would never be removed. The check is the live
    /// queue, not `isHeld`, which also counts a session whose disconnect is still running.
    @discardableResult
    public func registerSession(_ sessionID: SessionID, for playerID: PlayerID) -> UInt64? {
        registerSession(sessionID, for: playerID, connectionGeneration: nil)
    }

    /// `registerSession(_:for:)` for the connection of `connectionGeneration` only (#546, plan
    /// §3.0 row e): when the ID's live connection is another one (the accepted connection ended
    /// and the ID connected again), nothing is written and the answer is nil. The comparison and
    /// the write are one segment of this actor. With nil, the live connection is mapped.
    ///
    /// Not part of a bind that can refuse, so it commits its own hold before it returns (#546
    /// B3-4 D2, Codex M4): the mapping it made is committed, as before.
    package func registerSession(_ sessionID: SessionID, for playerID: PlayerID, connectionGeneration: UInt64?) -> UInt64? {
        guard let mapping = mapSession(sessionID, for: playerID, connectionGeneration: connectionGeneration) else { return nil }
        _ = commitMapping(sessionID, for: playerID, owner: mapping.owner)
        return mapping.generation
    }

    /// `registerSession(_:for:connectionGeneration:)` as a bind's provisional step (#1274, #546
    /// B3-4 D2): maps the player and takes a hold on the mapping, owned by the token it answers.
    /// The caller settles the hold exactly once: `commitMapping` once its bind bound, or
    /// `unregisterSession(_:for:owner:)` once it refused. A hold is pending: the pair becomes
    /// routable for player-targeted sends only at a commit (MF6), so a bind that refuses never
    /// made it routable. The record stays while any hold or the active mark is on it, so one
    /// call's undo never removes a mapping another call holds or committed.
    package func mapSession(_ sessionID: SessionID, for playerID: PlayerID, connectionGeneration: UInt64?) -> (generation: UInt64, owner: UInt64)? {
        guard let queue = sessionQueues[sessionID] else { return nil }
        if let connectionGeneration, queue.generation != connectionGeneration { return nil }
        lastMappingOwner += 1
        mappingHoldsTaken += 1
        let owner = lastMappingOwner
        mappingRecords[sessionID, default: [:]][playerID, default: MappingRecord()].holds.insert(owner)
        return (queue.generation, owner)
    }

    /// Undoes the hold of `owner` on the player's mapping to the session (#1274): a no-op when
    /// that hold isn't outstanding (settled already, or dropped with the connection). The
    /// mapping goes when no hold is left and none committed.
    package func unregisterSession(_ sessionID: SessionID, for playerID: PlayerID, owner: UInt64) {
        guard var record = mappingRecords[sessionID]?[playerID], record.holds.remove(owner) != nil else {
            redundantMappingUndos += 1
            return
        }
        mappingHoldsSettled += 1
        if record.holds.isEmpty && !record.active {
            mappingRecords[sessionID]?.removeValue(forKey: playerID)
            if mappingRecords[sessionID]?.isEmpty == true { mappingRecords.removeValue(forKey: sessionID) }
        } else {
            mappingRecords[sessionID]?[playerID] = record
        }
    }

    /// Commits the hold of `owner` (#1274, Codex S2 on the B3-4 plan): the mapping becomes
    /// active, routable for player-targeted sends, and stays until the connection's removal. False, with nothing changed, when that hold isn't
    /// outstanding: a commit after the connection's removal dropped the record (counted in
    /// `lateMappingCommits`; the binding's owner is the session's disconnect or the land's
    /// teardown), or after its own undo.
    package func commitMapping(_ sessionID: SessionID, for playerID: PlayerID, owner: UInt64) -> Bool {
        guard var record = mappingRecords[sessionID]?[playerID], record.holds.remove(owner) != nil else {
            lateMappingCommits += 1
            return false
        }
        mappingHoldsSettled += 1
        record.active = true
        mappingRecords[sessionID]?[playerID] = record
        playerSessions[playerID, default: []].insert(sessionID)
        lastMissingPlayerLogAt.removeValue(forKey: playerID)
        return true
    }

    /// Tests: the pending holds and whether the player's mapping to the session is active; nil
    /// when no record is kept.
    func mappingRecordForTesting(_ sessionID: SessionID, for playerID: PlayerID) -> (holds: Int, active: Bool)? {
        mappingRecords[sessionID]?[playerID].map { ($0.holds.count, $0.active) }
    }

    /// Tests: how many mapping records the transport keeps.
    func mappingRecordCountForTesting() -> Int { mappingRecords.values.reduce(0) { $0 + $1.count } } // unordered: count-contains

    /// Whether the connection of `generation` is `sessionID`'s live one (#1272, #546 B3-4 D1),
    /// read from the ledger without awaiting this actor: true live, false ended or replaced.
    /// Never nil: this transport knows every connection it accepted.
    public nonisolated func isLiveConnection(_ sessionID: SessionID, generation: UInt64) -> Bool? {
        liveConnections.withLock { $0[sessionID] == generation }
    }

    public nonisolated func liveConnection(of sessionID: SessionID) -> LiveConnection {
        liveConnections.withLock { $0[sessionID].map(LiveConnection.live) ?? .none }
    }

    /// Test hook: the sessions mapped to `playerID`.
    func playerSessionsForTesting(_ playerID: PlayerID) -> Set<SessionID> {
        playerSessions[playerID] ?? []
    }

    /// Returns once every current session's drain has handed its connection the frames queued
    /// before this call (for a benchmark that reads what its connections received). A session
    /// whose drain has ended (a failed send, a close marker, its removal) counts as flushed;
    /// sessions connected during the call aren't waited for. Event-driven: a flush marker per
    /// session, resumed by its drain.
    @_spi(Diagnostics) public func flushSessionQueues() async {
        // Every marker is yielded in this turn, before any wait: a frame queued after the call
        // lands behind its session's marker.
        let markers = sessionQueues.values.compactMap { queue in // unordered: concurrent-order-not-observable
            queue.queueFlushMarker().map { (queue, $0) }
        }
        if let hook = flushMarkersQueuedForTesting {
            await hook()
        }
        await withTaskGroup(of: Void.self) { group in
            for (queue, id) in markers {
                group.addTask { await queue.waitForFlush(id) }
            }
        }
    }

    /// Runs in `flushSessionQueues` after its markers are queued and before it waits (tests: a
    /// hold there orders a disconnect or a send against the queued markers).
    private var flushMarkersQueuedForTesting: (@Sendable () async -> Void)?

    func setFlushMarkersQueuedForTesting(_ hook: (@Sendable () async -> Void)?) {
        flushMarkersQueuedForTesting = hook
    }

    /// Tests (#1399): `hook` runs each time a flush's waiter parks on a current session's
    /// pending marker, so a row can read "the flush hasn't returned" after the park, not after
    /// a yield. Sessions connected later don't get it.
    func setFlushParkedForTesting(_ hook: (@Sendable () -> Void)?) {
        for queue in sessionQueues.values { // unordered: per-session-bookkeeping
            queue.flushWaiters.setOnParked(hook)
        }
    }

    /// Whether `enqueue` counts each frame in its queue's `pendingSends`. Off unless a harness
    /// turns it on, so production pays one branch per frame and no lock.
    private var countsPendingSends = false

    /// A harness's settle: from now on, count the frames queued per session until sent.
    /// A frame queued before this isn't counted; the settle turns it on before its pass's flush
    /// markers, which cover those frames.
    package func countPendingSendsForHarness() {
        countsPendingSends = true
    }

    /// Frames queued, while counting, over every current session and not yet sent by its drain
    /// (a harness's settle reads it in its final pass: a send queued after a flush's markers
    /// isn't flushed).
    package var pendingSendCount: Int {
        sessionQueues.values.reduce(0) { $0 + $1.pendingSends.value } // unordered: count-contains
    }

    /// Flush markers registered over every current session and not yet done (tests).
    func pendingFlushMarkersForTesting() -> Int {
        sessionQueues.values.reduce(0) { $0 + $1.flushWaiters.pendingCount } // unordered: count-contains
    }

    /// Closes the session once every frame queued for it so far has been handed to the
    /// connection, or after `timeout` if the drain doesn't get there (a client that stopped
    /// reading). Both end in `closeSession`, so the session is closed once. Frames queued after
    /// this call are dropped and counted. On NIO, "handed to the connection" means written to
    /// the channel before the close: a stalled client may still not receive them.
    ///
    /// `async` to match the requirement exactly: from an async caller holding the concrete type,
    /// a synchronous method loses overload resolution to the protocol extension's `async`
    /// default, which closes at once.
    public func closeSessionAfterQueuedFrames(_ sessionID: SessionID) async {
        closeSessionAfterQueuedFrames(sessionID, timeout: JoinFlipConfig.finalFrameCloseTimeout)
    }

    /// Only while the session's connection is the one with `generation` (nil: any); its delayed
    /// close (the bound) checks the generation again.
    public func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?) async {
        closeSessionAfterQueuedFrames(sessionID, timeout: JoinFlipConfig.finalFrameCloseTimeout, generation: generation)
    }

    /// `closeSessionAfterQueuedFrames(_:generation:)`, closing with `close` instead of 1000: the
    /// frames queued so far (an error explaining the close) reach the connection before the
    /// close. Only while the session's connection is the one with `generation` (nil: any).
    public func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose) async {
        closeSessionAfterQueuedFrames(sessionID, timeout: JoinFlipConfig.finalFrameCloseTimeout, generation: generation, close: close)
    }

    /// `closeSessionAfterQueuedFrames(_:)` with an explicit bound (tests).
    func closeSessionAfterQueuedFrames(
        _ sessionID: SessionID,
        timeout: Duration,
        generation: UInt64? = nil,
        close: SessionClose = .normal
    ) {
        if let generation, sessionQueues[sessionID]?.generation != generation { return }
        guard var queue = sessionQueues[sessionID], !queue.closeMarkerYielded else { return }
        queue.closeMarkerYielded = true
        queue.markerClose = close
        sessionQueues[sessionID] = queue
        if case .terminated = queue.continuation.yield(.close) {
            // The drain already ended (a failed send): nothing more can be written.
            Task { [weak self] in await self?.closeSession(sessionID, with: close, generation: generation) }
            return
        }
        Task { [weak self] in
            try? await safeTaskSleep(for: timeout)
            await self?.closeSessionAtBound(sessionID, with: close, generation: generation)
        }
    }

    /// The bound of `closeSessionAfterQueuedFrames` ran out: close, unless the connection with
    /// `generation` has gone (nil: any). A newer connection under the same ID is left alone.
    private func closeSessionAtBound(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        if let hook = delayedCloseForTesting { await hook(.willCheck(.bound)) }
        // The marker wasn't reached in time: the connection this close was for is still here,
        // its close still pending. Counted for tests that require every close at its marker.
        if let queue = sessionQueues[sessionID], queue.closeMarkerYielded,
           generation == nil || queue.generation == generation {
            finalFrameClosesAtBound += 1
        }
        await closeSession(sessionID, with: close, generation: generation)
        if let hook = delayedCloseForTesting { await hook(.didRun(.bound)) }
    }

    /// The drain of the connection with `generation` reached its close marker: close with the
    /// close the marker carries. A newer connection under the same ID is left alone.
    private func closeSessionAtMarker(_ sessionID: SessionID, generation: UInt64) async {
        if let hook = delayedCloseForTesting { await hook(.willCheck(.marker)) }
        if let queue = sessionQueues[sessionID], queue.generation == generation {
            await closeSession(sessionID, with: queue.markerClose)
        }
        if let hook = delayedCloseForTesting { await hook(.didRun(.marker)) }
    }

    /// Tests (#555): final-frame closes that ended by their bound, not at their marker: the drain
    /// hadn't reached the close marker when the timeout ran out.
    package private(set) var finalFrameClosesAtBound = 0

    /// The two closes `closeSessionAfterQueuedFrames` leaves behind, which can run after the
    /// connection they were for has gone (tests).
    package enum DelayedClose: Sendable {
        case marker
        case bound
    }

    package enum DelayedCloseStage: Sendable {
        /// Before the close checks which connection the session has.
        case willCheck(DelayedClose)
        /// After it closed, or left the session alone.
        case didRun(DelayedClose)
    }

    /// Awaited by a delayed close before its check and after it ran (tests: a hold at
    /// `willCheck` lets the test end the connection and reconnect the ID first). Nil outside
    /// tests, where the close doesn't suspend for it.
    private var delayedCloseForTesting: (@Sendable (DelayedCloseStage) async -> Void)?

    package func setDelayedCloseForTesting(_ hook: (@Sendable (DelayedCloseStage) async -> Void)?) {
        delayedCloseForTesting = hook
    }

    /// Closes the session's connection from the server side: the delegate is told the session
    /// disconnected (as for a client close), then the connection is closed. Every server close
    /// goes through here; a second call for the same session is a no-op.
    public func closeSession(_ sessionID: SessionID) async {
        await closeSession(sessionID, with: .normal)
    }

    /// `closeSession(_:)` with the close frame's code and reason. The leave happens here, before
    /// the connection closes: nothing the client sends after this reaches the land.
    public func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        await closeSession(sessionID, with: close, awaitingClosed: false)
    }

    /// `closeSession(_:with:)`; with `awaitingClosed`, it returns once the connection has closed
    /// (its close grace ended or the client's close frame arrived), when the connection can say
    /// so (`ClosedAwaitingConnection`). A server shutdown's sessions step uses it (#351).
    package func closeSession(_ sessionID: SessionID, with close: SessionClose, awaitingClosed: Bool) async {
        guard let queue = sessionQueues[sessionID] else { return }
        serverClosedSessions.insert(sessionID)
        await handleDisconnection(sessionID: sessionID)
        if close == .normal {
            try? await queue.connection.close()
        } else {
            try? await queue.connection.close(with: close)
        }
        let deadline = serverCloseConfirmDeadline(for: close)
        if let schedule = scheduleServerCloseExpiry {
            schedule(deadline) { [weak self] in
                await self?.expireUnconfirmedServerClose(sessionID)
            }
        } else {
            serverCloseExpiries[sessionID]?.task.cancel()
            nextServerCloseExpiryToken += 1
            let token = nextServerCloseExpiryToken
            let hold = serverCloseExpiryHold
            serverCloseExpiries[sessionID] = (token, Task { [weak self] in
                guard (try? await safeTaskSleep(for: deadline)) != nil else { return }
                await hold?()
                await self?.expireUnconfirmedServerClose(sessionID, token: token)
            })
        }
        // Waits only: nothing here reads or changes this transport's state after it.
        if awaitingClosed, let connection = queue.connection as? any ClosedAwaitingConnection {
            await connection.closed()
        }
    }

    /// `closeSession(_:with:)` while the connection is still the one with `generation`.
    public func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        if let generation, sessionQueues[sessionID]?.generation != generation { return }
        await closeSession(sessionID, with: close)
    }

    /// The server never reported the closed connection as disconnected: log it and stop
    /// waiting, so the set does not grow with connections whose callback never comes.
    /// `token`: the default schedule's, checked against the session's current entry, so an expiry
    /// that outlived its close (confirmed, then the session reconnected and was closed again)
    /// leaves the newer close alone. Nil: a test's schedule, by key as before.
    private func expireUnconfirmedServerClose(_ sessionID: SessionID, token: UInt64? = nil) {
        if let token {
            guard serverCloseExpiries[sessionID]?.token == token else { return }
        }
        serverCloseExpiries.removeValue(forKey: sessionID)
        guard sessionQueues[sessionID] == nil, serverClosedSessions.remove(sessionID) != nil else { return }
        unconfirmedServerClosesForTesting += 1
        logger.warning("Server-closed session was not confirmed by a disconnect callback", metadata: [
            "session": .string(sessionID.rawValue),
            "timeout": .string("\(serverCloseConfirmTimeout)"),
        ])
    }

    /// Sessions closed by `closeSession` still waiting for the server's disconnect callback (tests).
    func pendingServerClosedSessionCount() -> Int {
        serverClosedSessions.count
    }

    public nonisolated var supportsCloseSession: Bool { true }

    /// Generation of the session's current connection, or `nil` when it is not connected.
    ///
    /// Every `handleConnection` gives the connection a new generation, also when it reuses a
    /// `SessionID`. Frames stamped with an older generation are dropped by `sendSessionFrames`.
    public func connectionGeneration(for sessionID: SessionID) -> UInt64? {
        sessionQueues[sessionID]?.generation
    }

    /// Sends single-session frames in order. A frame whose `connectionGeneration` is set and
    /// differs from the session's current connection is dropped: it was produced for a connection
    /// that has ended.
    public func sendSessionFrames(_ frames: [SessionFrame]) async {
        for frame in frames {
            logOutgoing(frame.data, target: .session(frame.sessionID))
            guard let queue = sessionQueues[frame.sessionID] else {
                countMissingSessionDrop(frame.sessionID)
                logDropMissingSession(sessionID: frame.sessionID, bytes: frame.data.count)
                continue
            }
            if let generation = frame.connectionGeneration, generation != queue.generation {
                framesDroppedStaleGeneration += 1
                if logger.logLevel <= .debug {
                    logger.debug("Dropping frame for an ended connection", metadata: [
                        "session": .string(frame.sessionID.rawValue),
                        "frameGeneration": .stringConvertible(generation),
                        "currentGeneration": .stringConvertible(queue.generation),
                    ])
                }
                continue
            }
            enqueue(frame.data, kind: frame.kind, into: queue)
        }
    }

    // MARK: - Logging helpers

    //
    /// Logging strategy:
    /// - `debug` level logs a compact summary (direction, target/session, byte size).
    /// - `trace` level logs a best‑effort UTF‑8 preview of the full payload.
    ///
    /// To see detailed payload logs in your application, configure the logger that is
    /// passed into `WebSocketTransport` (or `LandServer`) with `.logLevel = .trace`.

    private func logIncoming(_ data: Data, from sessionID: SessionID) {
        let size = data.count

        if logger.logLevel <= .debug {
            logger.debug("WS ⇦ receive", metadata: [
                "session": .string(sessionID.rawValue),
                "bytes": .string("\(size)"),
            ])
        }

        // Log payload - only compute if trace logging is enabled
        if let preview = logger.safePreview(from: data) {
            logger.trace("WS ⇦ payload", metadata: [
                "session": .string(sessionID.rawValue),
                "payload": .string(preview),
            ])
        }
    }

    private func logOutgoing(_ data: Data, target: EventTarget) {
        let size = data.count

        let targetDescription: String = {
            switch target {
            case let .session(id):
                return "session(\(id.rawValue))"
            case let .player(id):
                return "player(\(id.rawValue))"
            case .broadcast:
                return "broadcast"
            case let .broadcastExcept(id):
                return "broadcastExcept(\(id.rawValue))"
            }
        }()

        if logger.logLevel <= .trace {
            logger.trace("WS ⇨ send", metadata: [
                "target": .string(targetDescription),
                "bytes": .string("\(size)"),
            ])
        }

        // Log payload - only compute if trace logging is enabled
        if let preview = logger.safePreview(from: data) {
            logger.trace("WS ⇨ payload", metadata: [
                "target": .string(targetDescription),
                "payload": .string(preview),
            ])
        }
    }

    private func logDropMissingSession(sessionID: SessionID, bytes: Int) {
        if lastMissingSessionLogAt.count > Self.missingTargetLogMapSoftLimit {
            lastMissingSessionLogAt.removeAll()
        }

        let now = Date()
        if let last = lastMissingSessionLogAt[sessionID],
           now.timeIntervalSince(last) < Self.missingTargetLogIntervalSeconds
        {
            return
        }
        lastMissingSessionLogAt[sessionID] = now

        if logger.logLevel <= .debug {
            logger.debug("WS ⇨ drop (session not found)", metadata: [
                "session": .string(sessionID.rawValue),
                "bytes": .string("\(bytes)"),
            ])
        }
    }

    private func logDropMissingPlayer(playerID: PlayerID, bytes: Int) {
        if lastMissingPlayerLogAt.count > Self.missingTargetLogMapSoftLimit {
            lastMissingPlayerLogAt.removeAll()
        }

        let now = Date()
        if let last = lastMissingPlayerLogAt[playerID],
           now.timeIntervalSince(last) < Self.missingTargetLogIntervalSeconds
        {
            return
        }
        lastMissingPlayerLogAt[playerID] = now

        if logger.logLevel <= .debug {
            logger.debug("WS ⇨ drop (player has no sessions)", metadata: [
                "player": .string(playerID.rawValue),
                "bytes": .string("\(bytes)"),
            ])
        }
    }
}

/// Whether `WebSocketTransport.handleConnection` registered the connection.
public enum ConnectionAcceptance: Sendable, Equatable {
    case accepted
    case rejected(ConnectionRejection)
}

/// Why `WebSocketTransport.handleConnection` rejected a connection.
public enum ConnectionRejection: Sendable, Equatable {
    /// The `SessionID` is still held by another connection: connected, being disconnected, or
    /// closed by the server and not yet confirmed. Callers pass a fresh ID per connection.
    case sessionIDInUse
    /// The transport has stopped (`stop()`): it accepts no connection again (#1215).
    case transportStopped
}

/// The type of a WebSocket data frame: text (its payload is UTF-8, a JSON message) or binary
/// (anything else, a MessagePack message). A frame's type follows the bytes it carries, so one
/// connection carries both: the JoinResponse is always JSON, and a hybrid configuration sends
/// JSON messages beside MessagePack state updates.
public enum WebSocketFrameKind: Sendable, Equatable {
    case text
    case binary
}

/// Abstract interface for a WebSocket connection
public protocol WebSocketConnection: Sendable {
    /// Sends `data` as one message in a frame of type `kind`, which the caller takes from the
    /// encoder that produced the bytes, never from their content.
    func send(_ data: Data, kind: WebSocketFrameKind) async throws
    func close() async throws
    /// Close with a status code and reason (`SessionClose`). The default calls `close()`.
    func close(with close: SessionClose) async throws
}

extension WebSocketConnection {
    public func close(with close: SessionClose) async throws {
        try await self.close()
    }
}

/// A connection that can report when it has closed: after a server close, once its close grace
/// ended or the client's close frame arrived. A server shutdown awaits it, so the close grace
/// it was given runs inside the shutdown's sessions step (#351).
package protocol ClosedAwaitingConnection: WebSocketConnection {
    /// Returns once the connection has closed.
    func closed() async
}

/// Who holds a player-to-session mapping (#1274, #546 B3-4 D2): the owner tokens still
/// pending (each call's token is unique, so a set is the plan's multiset) and whether a bind
/// committed it, which makes it active and routable (MF6).
private struct MappingRecord {
    var holds: Set<UInt64> = []
    var active = false
}
