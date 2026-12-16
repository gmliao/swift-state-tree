import Foundation
import SwiftStateTree
import Logging

/// Router for managing WebSocket connections and routing join requests to appropriate Lands.
///
/// LandRouter is responsible for:
/// - WS connection management (onConnect / onDisconnect)
/// - Join routing (landType → Land)
/// - Session binding (sessionToBound: the land instance a session joined)
/// - Message routing (forwarding messages to bound TransportAdapter)
///
/// ## Architecture
///
/// ```
/// WebSocket Endpoint
///        │
///        ▼
/// ┌─────────────────┐
/// │   LandRouter    │  ← WS connection management, Join routing
/// └────────┬────────┘
///          │
///    ┌─────┼─────┐
///    ▼     ▼     ▼
/// ┌─────┐┌─────┐┌─────┐
/// │ TA  ││ TA  ││ TA  │  ← TransportAdapter (protocol conversion)
/// └──┬──┘└──┬──┘└──┬──┘
///    ▼     ▼     ▼
/// ┌─────┐┌─────┐┌─────┐
/// │ LK  ││ LK  ││ LK  │  ← LandKeeper (state management)
/// └─────┘└─────┘└─────┘
/// ```
public actor LandRouter<State: StateNodeProtocol>: TransportDelegate {
    
    // MARK: - Dependencies
    
    private let landManager: LandManager<State>
    private let landTypeRegistry: LandTypeRegistry<State>
    private let transport: WebSocketTransport
    private let logger: Logger
    private let encodingConfig: TransportEncodingConfig
    /// The state-update features the lands' frames use (`LandManager.stateUpdateFeatures`):
    /// required of every join and echoed in `joinResponse`.
    private let stateUpdateFeatures: [String]
    private let codec: any TransportCodec
    /// The largest frame before the join is admitted (`HandshakeFrameLimit`); `nil`: no limit.
    private let maxHandshakeFrameBytes: Int?
    /// Refused frames a session may send before its join is admitted (`HandshakeFrameLimit`);
    /// `nil`: no budget.
    private let maxRefusedHandshakeFrames: Int?
    private let messageEncoder: any TransportMessageEncoder
    
    // MARK: - Session Management
    
    /// Maps sessionID to clientID for connected sessions
    private var sessionToClient: [SessionID: ClientID] = [:]
    /// Connection generation read when the session's connection was accepted (passed to the
    /// land's adapter on join, so its frames are stamped for that connection).
    private var sessionToConnectionGeneration: [SessionID: UInt64] = [:]
    /// Sessions refused for a frame over the pre-join limit (`HandshakeFrameLimit`), until their
    /// close is reported: every later frame from them is dropped.
    private var refusedSessions: Set<SessionID> = []
    /// Frames dropped from refused sessions (tests).
    private(set) var framesDroppedAfterRefusalForTesting = 0
    /// Tests: admissions the router answered as denied (`.success(nil)` with no close as its
    /// answer), counted where the denial is decided, before any frame goes out (#1564 M1).
    private(set) var joinsDeniedForTesting = 0
    /// Each connected session's refused pre-join frames so far (`maxRefusedHandshakeFrames`).
    private var refusedHandshakeFrames: [SessionID: Int] = [:]
    
    /// The land instance each session is bound to, from the bind on (#390).
    private var sessionToBound: [SessionID: BoundLand] = [:]
    /// Instances being stopped (`closeSessions(boundTo:)`, #102): a join holding one of their
    /// containers binds no session to it. Never cleared: an epoch isn't reused.
    private var closingEpochs: Set<Epoch> = []

    /// A session's land **instance**, not its ID: after the ID is detached (`detachLand`) or
    /// stored again, the session's frames, acks and leave still go to the instance it joined.
    ///
    /// The adapter is held weakly, as `LandManager`'s detached entries hold their keeper: the
    /// router never keeps a destroyed instance alive. The instance has ended when the adapter
    /// is gone or the manager no longer has its epoch (`LandManager.isLive`); a forward then
    /// answers as for a land that no longer exists.
    private struct BoundLand {
        let landID: LandID
        let epoch: Epoch
        weak var adapter: TransportAdapter?
    }

    /// The bound instance's adapter, or `nil` once that instance has ended. One manager hop, as
    /// the lookup by ID it replaces; none when the adapter is already gone.
    private func liveAdapter(of bound: BoundLand) async -> TransportAdapter? {
        guard let adapter = bound.adapter else { return nil }
        guard await landManager.isLive(landID: bound.landID, epoch: bound.epoch) else { return nil }
        return adapter
    }
    
    /// Maps sessionID to auth info (from JWT or other auth mechanisms)
    private var sessionToAuthInfo: [SessionID: AuthenticatedInfo] = [:]

    /// Set by `stopAccepting` (a server shutdown, #351) and never cleared: a connection that
    /// reaches `onConnect` afterwards is closed at once, and a join is refused in the segment
    /// that would bind it, so every session bound before is one `closeSessionsForShutdown` sees.
    private(set) var isShuttingDown = false
    
    /// Guest session factory (optional)
    private let createGuestSession: (@Sendable (SessionID, ClientID) -> PlayerSession)?
    /// See `init(authenticatesPlayers:)`.
    private let authenticatesPlayers: Bool
    
    // MARK: - Handshake State Machine
    
    /// Handshake phase for managing join protocol
    private enum HandshakePhase {
        case awaitingJoin    // Waiting for join (only accepts JSON join)
        /// A join in progress (#97, #99): set in the segment of the join's checks, before its
        /// first await, and held until the join ends. A second join meanwhile gets
        /// `JOIN_IN_PROGRESS`. Once an in-turn join is admitted (`JoinAttempt.admitted`, #69),
        /// frames are decoded with the configured encoding and go to the land's adapter, which
        /// defers them until after OnJoin.
        case joining(JoinAttempt)
        case joined          // Handshake completed (uses configured encoding)

        /// Frames are decoded as in the handshake: JSON only.
        var decodesAsHandshake: Bool {
            switch self {
            case .awaitingJoin: true
            case .joining(let attempt): attempt.admitted == nil
            case .joined: false
            }
        }
    }

    /// A client frame being refused, with the connection it came on: the session's connection
    /// generation when the frame arrived (`onMessage`). A refusal counts against the session's
    /// budget only with one, and only while that connection is still the session's: the error
    /// may go out after an await, by when the ID may be a new connection's. A refusal that is
    /// the server's doing (a land shutting down, a join superseded) passes `nil`.
    private struct RefusedFrame {
        let generation: UInt64?

        /// `nil` when the join failed because the land is shutting down (the client is told to
        /// retry) or because a newer join of the player superseded it (#860): neither is its
        /// frame's doing.
        func unlessServerCaused(_ error: any Error) -> RefusedFrame? {
            switch error as? JoinError {
            case .landShuttingDown?, .superseded?: return nil
            default: return self
            }
        }
    }

    /// A join in progress.
    ///
    /// **Its ticket is `number`.** Every router write after one of the join's awaits happens in
    /// a segment that first checks the phase still holds this attempt (`isCurrent`). The phase
    /// goes in `onDisconnect`, and a later join of the same session is a new number, so the
    /// check fails for an attempt whose session ended or that was replaced. With one
    /// `SessionID` per connection (the transport rejects a held ID), the phase entry belongs to
    /// one connection, and a per-session `GenerationTable` ticket would carry nothing the
    /// number doesn't. `isCurrent` is the one place to change if one is wanted.
    private struct JoinAttempt {
        let number: UInt64
        /// Set once an in-turn join is admitted: it waits for its flip (#69).
        var admitted: AdmittedJoin?
        /// The join's request, for the timeout's error (#104).
        var requestID: String = ""
        /// When the join budget runs out (#104); `nil` when disabled.
        var deadline: ContinuousClock.Instant?
        /// The land's adapter, once the attempt is bound to it: the budget then runs out
        /// `waiting for admission`, and the timeout's error goes through that adapter.
        var boundAdapter: TransportAdapter?
        /// The budget's timer, cancelled when the attempt leaves the phase.
        var timer: Task<Void, Never>?
        /// The budget ran out and the router is asking the adapter whether the admission
        /// started (`joinBudgetExpired`): a refused admission's handler leaves the answer to it.
        var expiring = false
        /// The error the join's handler would have answered with, had its admission not
        /// returned (no join, or a throw) while `expiring`: refused because the budget ran
        /// out, denied, or failed. The budget's timeout answers it, either way, and as the
        /// handler would: `superseded` with the 4017 close behind the frame (#860).
        var unanswered: (code: ErrorCode, message: String, superseded: Bool, voided: Bool)?
        /// The budget's timeout cancelled this attempt's join in the keeper and returned
        /// (#1097, I1). Read only for a join the cancel voided before its insert: the handler
        /// then answers the timeout. A mark of its own: `expiring` is cleared as before, so a
        /// denial that raced the cancel isn't left to an expiry that has already returned.
        var budgetCancelled = false
        /// Marked by the adapter when the budget's timeout ends the admission before it
        /// started, so the admission is refused when it runs (#242).
        var end = JoinAttemptEnd()
    }

    /// An in-turn join admitted to a land's adapter, waiting for its flip (#69).
    private struct AdmittedJoin {
        let landID: LandID
        let requestID: String
        let adapter: TransportAdapter
    }

    /// The last join attempt number issued (`JoinAttempt.number`).
    private var lastJoinAttempt: UInt64 = 0

    /// Forced-interleaving hold points (tests only; a no-op unless installed).
    private var holds = HoldPoints<LandRouterHoldPoint>()

    /// Each connect's ticket, issued before its await and ended by the session's removal: the
    /// connect's write after the await lands only if no removal (a disconnect, a shutdown's
    /// close) or later connect came between (#1215).
    private var connectTickets = GenerationTable<RouterConnectKey>()

    /// Overrides this router's handshake encoder so tests can force a JoinResponse failure.
    private var joinResponseEncoderForTesting: (@Sendable (TransportMessage) throws -> Data)?

    /// Installs the override on the router actor before the test sends its join.
    func installJoinResponseEncoderForTesting(_ encode: @escaping @Sendable (TransportMessage) throws -> Data) {
        joinResponseEncoderForTesting = encode
    }

    /// Installs (or, with `nil`, removes) the hold hook (tests).
    func installHolds(_ hook: (@Sendable (LandRouterHoldPoint) async -> Void)?) {
        holds.install(hook)
    }
    
    /// Tracks handshake phase for each session. Written through `setPhase`, which cancels a
    /// replaced join attempt's budget timer.
    private var sessionHandshakePhase: [SessionID: HandshakePhase] = [:]

    /// Sets (or, with `nil`, removes) the session's phase; a join attempt it replaces loses its
    /// budget timer (#104).
    private func setPhase(_ phase: HandshakePhase?, for sessionID: SessionID) {
        if case .joining(let current) = sessionHandshakePhase[sessionID] {
            var keepsTimer = false
            if case .joining(let next) = phase, next.number == current.number { keepsTimer = next.timer != nil }
            if !keepsTimer { current.timer?.cancel() }
        }
        sessionHandshakePhase[sessionID] = phase
    }

    /// Tests only: replaces `JoinTimeoutConfig.budget`; `.zero` disables it.
    private var joinTimeoutForTesting: Duration?

    /// Error frames the lookup's timeout handed to the transport (tests).
    private(set) var lookupTimeoutFramesForTesting = 0

    /// Expired join budgets checked so far, acted on or not (tests).
    private(set) var joinBudgetChecksForTesting = 0

    /// Tests only: see `joinTimeoutForTesting`.
    func setJoinTimeoutForTesting(_ budget: Duration?) {
        joinTimeoutForTesting = budget
    }

    /// The join budget in effect for a join starting now. Internal: #1536's control reads it.
    var joinBudget: Duration? {
        guard let override = joinTimeoutForTesting else { return JoinTimeoutConfig.currentBudget }
        return override == .zero ? nil : override
    }

    /// The metrics timed-out joins count in (tests may replace it).
    var joinTimeoutMetrics = JoinTimeoutMetrics.shared

    /// Tests only: see `joinTimeoutMetrics`.
    func setJoinTimeoutMetricsForTesting(_ metrics: JoinTimeoutMetrics) {
        joinTimeoutMetrics = metrics
    }
    
    // MARK: - Configuration
    
    /// Allow auto-creating land when join with instanceId but land doesn't exist.
    ///
    /// **Security Note**: When `true`, clients can create rooms by specifying any instanceId.
    /// This is useful for demo/testing but should be `false` in production.
    /// Default: `false` (secure: prevent unauthorized room creation)
    private let allowAutoCreateOnJoin: Bool
    
    // MARK: - Initialization
    
    /// Initialize a LandRouter.
    ///
    /// - Parameters:
    ///   - landManager: Manager for Land instances
    ///   - landTypeRegistry: Registry for landType → LandDefinition mapping
    ///   - transport: WebSocket transport for sending messages
    ///   - createGuestSession: Optional factory for creating guest sessions
    ///   - authenticatesPlayers: The land type authenticates players (a JWT validator or
    ///     configuration is set): a session without a token can't name a `playerID` (#209).
    ///     The default, `false`, fails open: a router constructed directly lets a tokenless
    ///     session name any `playerID`, so pass `true` whenever the land authenticates players.
    ///   - allowAutoCreateOnJoin: Allow auto-creating land when join with instanceId but land doesn't exist (default: false)
    ///   - maxHandshakeFrameBytes: The largest frame a session may send before its join is admitted
    ///     (`HandshakeFrameLimit`, default from `HANDSHAKE_FRAME_MAX_BYTES`, 8 KiB); `nil`: no
    ///     limit. A larger frame is refused before it is parsed, and the session is closed (1009).
    ///   - maxRefusedHandshakeFrames: Refused frames a session may send before its join is
    ///     admitted (`HandshakeFrameLimit`, default from `HANDSHAKE_REFUSED_FRAME_BUDGET`, 8);
    ///     `nil`: no budget. The next refused frame gets its error, then the session is closed
    ///     (1008).
    ///   - logger: Optional logger instance
    public init(
        landManager: LandManager<State>,
        landTypeRegistry: LandTypeRegistry<State>,
        transport: WebSocketTransport,
        createGuestSession: (@Sendable (SessionID, ClientID) -> PlayerSession)? = nil,
        authenticatesPlayers: Bool = false,
        allowAutoCreateOnJoin: Bool = false,
        transportEncoding: TransportEncodingConfig = .jsonOpcode,
        maxHandshakeFrameBytes: Int? = HandshakeFrameLimit.fromEnvironment(),
        maxRefusedHandshakeFrames: Int? = HandshakeFrameLimit.refusedFrameBudgetFromEnvironment(),
        logger: Logger? = nil
    ) {
        self.landManager = landManager
        self.landTypeRegistry = landTypeRegistry
        self.transport = transport
        self.createGuestSession = createGuestSession
        self.authenticatesPlayers = authenticatesPlayers
        self.allowAutoCreateOnJoin = allowAutoCreateOnJoin
        self.encodingConfig = transportEncoding
        self.maxHandshakeFrameBytes = maxHandshakeFrameBytes
        self.maxRefusedHandshakeFrames = maxRefusedHandshakeFrames
        self.stateUpdateFeatures = landManager.stateUpdateFeatures
        self.codec = transportEncoding.makeCodec()
        self.messageEncoder = transportEncoding.makeMessageEncoder()
        let resolvedLogger = logger ?? createColoredLogger(
            loggerIdentifier: "com.swiftstatetree.transport",
            scope: "LandRouter"
        )
        self.logger = resolvedLogger
        JoinTimeoutConfig.warnIfDeprecatedKeySet(resolvedLogger)

        resolvedLogger.info("LandRouter encoding configured", metadata: [
            "messageEncoding": .string(self.messageEncoder.encoding.rawValue),
            "codecEncoding": .string(self.codec.encoding.rawValue)
        ])
    }
    
    // MARK: - Connection Management
    
    /// Called when a client connects via WebSocket. `sessionID` is never reused across connections: a host or transport passes a fresh ID for every connection, also after the old one is fully gone (the contract, #652).
    ///
    /// - Parameters:
    ///   - sessionID: The session identifier
    ///   - clientID: The client identifier
    ///   - authInfo: Optional authenticated information (e.g., from JWT validation)
    public func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo? = nil) async {
        // A shutdown started: nothing is recorded, and the connection is closed at once. The
        // transport's disconnect callback then finds no session here and does nothing.
        if isShuttingDown {
            logger.info("Connection closed: server shutting down", metadata: ["session": .string(sessionID.rawValue)])
            await transport.closeSession(sessionID, with: .goingAway)
            return
        }
        sessionToClient[sessionID] = clientID
        // A connect replaces the authentication cached for the session ID, nil included (#1159):
        // a connection that reuses an ID doesn't inherit an earlier one's identity. In the
        // segment of the client and the phase, before the await below, so a join that runs
        // during that await reads this connection's value.
        sessionToAuthInfo[sessionID] = authInfo
        setPhase(.awaitingJoin, for: sessionID)  // Initialize handshake state
        // The await above is in the shutting-down branch, which returns: on this path the
        // ticket is issued in the connect's first segment, with its writes.
        let ticket = connectTickets.issue(RouterConnectKey(sessionID)) // lint-allow: ticket-after-await
        await holds.at(.connectGenerationRead)
        let connectionGeneration = await transport.connectionGeneration(for: sessionID)
        // A removal during the await ended the ticket: the session is gone, and writing its
        // generation back would leave an entry nothing removes.
        _ = connectTickets.ifCurrent(ticket) { _ in
            sessionToConnectionGeneration[sessionID] = connectionGeneration
        }

        if let authInfo = authInfo {
            logger.info("Client connected (authenticated): session=\(sessionID.rawValue), clientID=\(clientID.rawValue), playerID=\(authInfo.playerID)")
        } else {
            logger.info("Client connected: session=\(sessionID.rawValue), clientID=\(clientID.rawValue)")
        }
    }
    
    /// Called when a client disconnects.
    ///
    /// - Parameters:
    ///   - sessionID: The session identifier
    ///   - clientID: The client identifier
    public func onDisconnect(sessionID: SessionID, clientID: ClientID) async {
        await holds.at(.disconnectEntry)
        refusedSessions.remove(sessionID)
        // The connection this disconnect is for, read before the removal: the adapter acts on
        // the forward only while it still knows the ID by this connection (#1159). The value is
        // the last connect's under the ID, so this relies on the transport reporting a
        // connection's disconnect before the next connect on its ID.
        let generation = sessionToConnectionGeneration[sessionID]
        let bound = removeSession(sessionID)
        await forwardDisconnect(bound, sessionID: sessionID, clientID: clientID, generation: generation)
    }

    /// Tells the adapter of the instance `bound` names that the session is gone; a detached
    /// one included (#390). Call in the segment that removed the session.
    ///
    /// `generation` is the connection the session was removed for. The forward runs in a Task,
    /// so a transport that reuses the ID can connect and join again before it reaches the
    /// adapter; the adapter then leaves the newer connection's registration alone (#1159).
    private func forwardDisconnect(_ bound: BoundLand?, sessionID: SessionID, clientID: ClientID, generation: UInt64?) async {
        if let bound {
            let landID = bound.landID
            // Counted in the removal's segment, so a shutdown that snapshots the sessions after
            // it waits for this forward (`closeSessionsForShutdown`).
            disconnectForwardsInFlight += 1
            if let adapter = await liveAdapter(of: bound) {
                let log = logger
                let holds = self.holds
                Task {
                    await holds.at(.disconnectForwarding)
                    await adapter.onDisconnect(sessionID: sessionID, clientID: clientID, generation: generation)
                    await holds.at(.disconnectForwarded)
                    await self.disconnectForwardEnded()
                    log.info("Client disconnected: session=\(sessionID.rawValue), landID=\(landID.rawValue)")
                }
            } else {
                disconnectForwardEnded()
            }
        } else {
            logger.info("Client disconnected (was not joined): session=\(sessionID.rawValue)")
        }
    }
    
    /// Removes the session's state, in one synchronous segment, and returns the land instance it
    /// was bound to. A join's admission still on its way is refused when it runs (#242): the
    /// adapter's ended set alone can evict the session before the admission reaches the queue.
    private func removeSession(_ sessionID: SessionID) -> BoundLand? {
        let bound = sessionToBound[sessionID]
        sessionToClient.removeValue(forKey: sessionID)
        sessionToConnectionGeneration.removeValue(forKey: sessionID)
        connectTickets.end(RouterConnectKey(sessionID))
        sessionToAuthInfo.removeValue(forKey: sessionID)
        sessionToBound.removeValue(forKey: sessionID)
        refusedHandshakeFrames.removeValue(forKey: sessionID)
        if case .joining(let current) = sessionHandshakePhase[sessionID] { current.end.markEnded() }
        setPhase(nil, for: sessionID)  // Clean up handshake state (and a join's budget timer)
        return bound
    }

    // MARK: - Pending flip waits (tests, #555)

    /// In-turn joins admitted whose flip answer (`flipEnded`) hasn't ended yet.
    private var pendingFlipWaits = 0
    private var noPendingFlipWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextNoPendingFlipWaiter = 0

    private func flipWaitEnded() {
        pendingFlipWaits -= 1
        guard pendingFlipWaits == 0 else { return }
        let waiters = noPendingFlipWaiters.values // unordered: concurrent-order-not-observable
        noPendingFlipWaiters.removeAll()
        for waiter in waiters { waiter.resume() } // unordered: concurrent-order-not-observable
    }

    /// Tests: the flip waits in progress.
    package func pendingFlipWaitCountForTesting() -> Int { pendingFlipWaits }

    /// The connection generation the router holds for `sessionID` (tests, #1215).
    func connectionGenerationForTesting(_ sessionID: SessionID) -> UInt64? { sessionToConnectionGeneration[sessionID] }

    /// Tests: returns once no in-turn join's flip answer (`flipEnded`) is owed, so a test
    /// knows every admitted join has flipped or failed, or when the waiting task is cancelled.
    /// Each waiter is removed under the router's isolation and resumed exactly once.
    ///
    /// - Parameter registered: called once the waiter is stored (not when it returns at once or
    ///   is cancelled first), so a test acts after registration rather than after a delay. It has
    ///   finished by the time the waiter returns.
    package func waitForNoPendingFlipForTesting(registered: @escaping @Sendable () async -> Void = {}) async {
        if pendingFlipWaits == 0 { return }
        let id = nextNoPendingFlipWaiter
        nextNoPendingFlipWaiter += 1
        // Joined before returning, so the acknowledgement has run when the waiter returns.
        var acknowledgement: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                noPendingFlipWaiters[id] = continuation
                acknowledgement = Task { await registered() }
            }
        } onCancel: {
            Task { await self.cancelNoPendingFlipWaiter(id) }
        }
        await acknowledgement?.value
    }

    private func cancelNoPendingFlipWaiter(_ id: Int) {
        noPendingFlipWaiters.removeValue(forKey: id)?.resume()
    }

    // MARK: - Shutdown (#351)

    /// Disconnects removed here whose leave is still being forwarded to their land.
    private var disconnectForwardsInFlight = 0
    private var disconnectForwardWaiters: [CheckedContinuation<Void, Never>] = []

    private func disconnectForwardEnded() {
        disconnectForwardsInFlight -= 1
        guard disconnectForwardsInFlight == 0 else { return }
        let waiters = disconnectForwardWaiters
        disconnectForwardWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once no disconnect is being forwarded (including ones that start meanwhile).
    private func waitForDisconnectForwards() async {
        while disconnectForwardsInFlight > 0 {
            await holds.at(.waitingForDisconnectForwards)
            // Checked again in the waiter's own segment: a hold may have let the forwards end.
            guard disconnectForwardsInFlight > 0 else { break }
            await withCheckedContinuation { disconnectForwardWaiters.append($0) }
        }
    }

    /// Tests only (#555): returns once no disconnect is being forwarded to a land, so a test's
    /// disconnect, or one the server's own close started (a supersede), has reached its adapter.
    package func waitForDisconnectForwardsForTesting() async {
        await waitForDisconnectForwards()
    }

    /// Stops accepting: from this segment on, a connection is closed in `onConnect` and a join
    /// is refused before it binds. Never undone.
    package func stopAccepting() {
        isShuttingDown = true
    }

    /// Closes every session this router holds with `close`, joined or not, and returns once each
    /// joined session's leave has run through its land's membership queue (applied or rejected).
    ///
    /// A disconnect that arrived just before (its session already gone from the router, its leave
    /// forwarded by `onDisconnect`) is awaited as well, without counting in `progress`.
    ///
    /// The leaves are awaited, not spawned as `onDisconnect` does, so the caller knows they are
    /// done: OnLeave and its resolvers ran, and the leave is in the land's record. Leaves of
    /// different lands run concurrently; one land's run in order on its queue. The caller bounds
    /// this call as a whole (`progress` says how far it got); leaves still queued when its
    /// deadline passes are rejected once the land starts its destruction.
    ///
    /// Call after `stopAccepting`, so the snapshot holds every session that can still join.
    package func closeSessionsForShutdown(close: SessionClose = .goingAway, progress: ShutdownLeaveProgress) async {
        // Every session's cleanup in this one segment, the same as `onDisconnect`'s: the
        // transport's own callback for the close below then finds no session here and does
        // nothing, and a disconnect that arrives meanwhile finds nothing to forward twice.
        // The leaves below run as task-group children: their order is set by the group's scheduling,
        // and it reaches land state through OnLeave. The keeper records the order it applied, so
        // replay follows the recording; sorting this loop wouldn't make the order deterministic.
        let sessions = sessionToClient.map { (sessionID: $0.key, clientID: $0.value, bound: removeSession($0.key)) } // unordered: concurrent-order-not-observable
        var leaves: [(sessionID: SessionID, clientID: ClientID, adapter: TransportAdapter?)] = []
        for session in sessions {
            var adapter: TransportAdapter?
            if let bound = session.bound {
                // The instance it joined, a detached one included (#390).
                adapter = await liveAdapter(of: bound)
            }
            leaves.append((session.sessionID, session.clientID, adapter))
        }
        progress.expect(leaves: leaves.filter { $0.adapter != nil }.count, sessions: leaves.count)
        let transport = self.transport
        // A disconnect that arrived just before the shutdown was removed here already and its
        // leave forwarded in its own task: awaited too, so its OnLeave isn't cut by the destroy.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.waitForDisconnectForwards() }
            for leave in leaves {
                group.addTask {
                    await Self.leaveAndClose(
                        sessionID: leave.sessionID, clientID: leave.clientID, adapter: leave.adapter,
                        close: { close }, transport: transport,
                        leaveFinished: { progress.leaveFinished() }, closed: { progress.sessionClosed() }
                    )
                }
            }
        }
    }

    /// One session's leave and close, as a shutdown or a land stop does them: the adapter's
    /// `onDisconnect` (OnLeave through the land's membership queue), awaited, then the close,
    /// awaited until the connection has closed (the close grace included). Neither throws, so a
    /// caller always gets past it. One body for both, so they can't drift apart (#102).
    ///
    /// `close` is read when the close request is issued, after the leave (#535 D10).
    private static func leaveAndClose(
        sessionID: SessionID,
        clientID: ClientID,
        adapter: TransportAdapter?,
        close: @Sendable () -> SessionClose,
        transport: WebSocketTransport,
        beforeLeave: @Sendable () async -> Void = {},
        leaveFinished: @Sendable () -> Void = {},
        afterLeave: @Sendable () async -> Void = {},
        closed: @Sendable () -> Void = {}
    ) async {
        if let adapter {
            await beforeLeave()
            await adapter.onDisconnect(sessionID: sessionID, clientID: clientID)
            leaveFinished()
        }
        await afterLeave()
        await transport.closeSession(sessionID, with: close(), awaitingClosed: true)
        closed()
    }

    // MARK: - Land stop (#102)

    /// Closes every session bound to the instance with `epoch`, joined or still joining, with
    /// `close`, and returns once each one's leave has run through that instance's membership
    /// queue and its connection has closed (a land stop, `NIOLandServer.stopLand`).
    ///
    /// In one segment it marks the epoch closing, so a join holding that instance's container
    /// binds no session to it from now on (the bind checks `closingEpochs` in its own segment),
    /// and removes each bound session; a joining one's attempt ends, so its admission is
    /// refused (#242). The transport's own callback for the close then finds nothing here. Each
    /// session then goes through `leaveAndClose`, as in a shutdown, concurrently. A disconnect
    /// already being forwarded to the instance isn't awaited: it isn't the stop's session any
    /// more, and the destroy rejects a leave still queued.
    ///
    /// The removed sessions count as disconnects being forwarded, from the removal's segment
    /// until each one's leave has run: a host shutdown that starts meanwhile no longer finds
    /// them in its snapshot, and waits for their leaves (`closeSessionsForShutdown`) before it
    /// destroys the instance.
    ///
    /// `close` is read per session when its close request is issued, after its leave (#535
    /// D10): a stop's code is the land's cause as of that request, so a land that fails while
    /// its stop runs closes the sessions not yet closed with 4016. The request then hops to the
    /// transport; a failure during that last hop still leaves the earlier code.
    package func closeSessions(boundTo epoch: Epoch, close: @escaping @Sendable () -> SessionClose) async {
        closingEpochs.insert(epoch)
        let bound = sessionToBound.filter { $0.value.epoch == epoch }.map(\.key) // unordered: concurrent-order-not-observable
        let sessions = bound.map { sessionID -> (sessionID: SessionID, clientID: ClientID?, bound: BoundLand?) in
            (sessionID, sessionToClient[sessionID], removeSession(sessionID))
        }
        disconnectForwardsInFlight += sessions.count
        await holds.at(.stopSnapshot)
        var leaves: [(sessionID: SessionID, clientID: ClientID?, adapter: TransportAdapter?)] = []
        for session in sessions {
            var adapter: TransportAdapter?
            if let bound = session.bound, session.clientID != nil {
                adapter = await liveAdapter(of: bound)
            }
            leaves.append((session.sessionID, session.clientID, adapter))
        }
        let transport = self.transport
        let holds = self.holds
        await withTaskGroup(of: Void.self) { group in
            for leave in leaves {
                group.addTask {
                    await Self.leaveAndClose(
                        sessionID: leave.sessionID, clientID: leave.clientID ?? ClientID(""),
                        adapter: leave.clientID == nil ? nil : leave.adapter,
                        close: close, transport: transport,
                        beforeLeave: { await holds.at(.stopLeave(leave.sessionID), isolation: nil) },
                        afterLeave: { await self.disconnectForwardEnded() }
                    )
                }
            }
        }
    }

    /// The instance with `epoch` is destroyed (its stop's `forceShutdown` returned): its closing
    /// mark goes, so `closingEpochs` holds only stops in progress. A join still holding that
    /// instance's container binds, and its admission is refused by the destroyed keeper.
    package func endClosing(epoch: Epoch) {
        closingEpochs.remove(epoch)
    }

    /// Instances marked closing (tests).
    var closingEpochCountForTesting: Int { closingEpochs.count }

    // MARK: - Message Handling

    /// What a handshake-phase frame decodes to (`decodeHandshakeFrame`).
    enum HandshakeFrameDecode {
        /// An empty frame.
        case empty
        /// A frame that doesn't start like JSON (`{` or `[`); only JSON is accepted before join.
        case notJSON
        case message(TransportMessage)
    }

    /// What a frame after the handshake decodes to (`decodePostHandshakeFrame`).
    enum PostHandshakeFrameDecode {
        /// A sync ack (#332), forwarded to the bound land's adapter as is.
        case syncAck(UInt64)
        case message(TransportMessage)
    }

    /// Decodes a frame received before the handshake completes: JSON only, either the opcode
    /// array format or the JSON object format. A static function of the client's bytes, so the
    /// decoder fuzz tests (#528) run this exact code; `onMessage` acts on the result.
    static func decodeHandshakeFrame(
        _ message: Data,
        sessionID: SessionID,
        logger: Logger
    ) throws -> HandshakeFrameDecode {
        guard let firstByte = message.first else {
            return .empty
        }

        let transportMsg: TransportMessage
        // Check if message is JSON (starts with { or [)
        if firstByte == 0x7b || firstByte == 0x5b {  // '{' or '['
            // Checked before this decode parses it (#362); the decodes below don't check again.
            try PayloadNesting.checkClientJSON(message)
            // Try JSON opcode array format first
            if let json = try? JSONSerialization.jsonObject(with: message),
               let array = json as? [Any],
               array.count >= 1,
               let firstElement = array[0] as? Int,
               firstElement >= 101 && firstElement <= 106 {
                // JSON opcode array format
                transportMsg = try OpcodeTransportMessageDecoder().decode(from: message)

                if logger.logLevel <= .debug {
                    logger.debug("Handshake: Decoded JSON opcode array format", metadata: [
                        "sessionID": .string(sessionID.rawValue),
                        "opcode": .string("\(firstElement)")
                    ])
                }
            } else {
                // JSON object format
                let jsonCodec = TransportEncodingConfig.json.makeCodec()
                transportMsg = try jsonCodec.decode(TransportMessage.self, from: message)

                if logger.logLevel <= .debug {
                    logger.debug("Handshake: Decoded JSON object format", metadata: [
                        "sessionID": .string(sessionID.rawValue),
                        "kind": .string(transportMsg.kind.rawValue)
                    ])
                }
            }
        } else {
            return .notJSON
        }
        return .message(transportMsg)
    }

    /// Decodes a frame received after the handshake, in the configured encoding. A static
    /// function of the client's bytes, so the decoder fuzz tests (#528) run this exact code.
    static func decodePostHandshakeFrame(
        _ message: Data,
        codec: any TransportCodec,
        sessionID: SessionID,
        logger: Logger
    ) throws -> PostHandshakeFrameDecode {
        // With a JSON codec every frame is checked before this decode parses it (#362), and the
        // decodes below don't check again. A forwarded frame is checked again by the adapter's
        // pipeline, which decodes it again: once per decode, not once per frame. A MessagePack
        // codec unpacks at the client limit (`decodeClientFrame`); the sync ack parser checks its
        // own JSON form.
        if codec.encoding != .messagepack {
            try PayloadNesting.checkClientJSON(message)
        }
        // A sync ack (#332) isn't a TransportMessage: it goes to the bound land's adapter
        // as is, never to the keeper. Only a frame that starts like one is parsed.
        if let seq = SyncAckFrame.parse(message) {
            return .syncAck(seq)
        }
        let transportMsg: TransportMessage
        if codec.encoding == .messagepack {
            // MessagePack codec handles both map and opcode-array formats.
            transportMsg = try codec.decodeClientFrame(TransportMessage.self, from: message)
        } else if let json = try? JSONSerialization.jsonObject(with: message),
                  let array = json as? [Any],
                  array.count >= 1,
                  let firstElement = array[0] as? Int,
                  firstElement >= 101 && firstElement <= 106
        {
            // JSON opcode array format
            if logger.logLevel <= .debug {
                logger.debug("Detected opcode array format message", metadata: [
                    "sessionID": .string(sessionID.rawValue),
                    "opcode": .string("\(firstElement)")
                ])
            }
            transportMsg = try OpcodeTransportMessageDecoder().decode(from: message)
        } else {
            // Standard JSON object format
            transportMsg = try codec.decode(TransportMessage.self, from: message)
        }
        return .message(transportMsg)
    }
    
    /// Called when a message is received from a client.
    ///
    /// Routes the message to the appropriate handler based on message type:
    /// - JoinRequest: Handled by LandRouter
    /// - Other messages: Forwarded to bound TransportAdapter
    ///
    /// - Parameters:
    ///   - message: The raw message data
    ///   - sessionID: The session that sent the message
    public func onMessage(_ message: Data, from sessionID: SessionID) async {
        // A refused session is closing: nothing it sends is read.
        if refusedSessions.contains(sessionID) {
            framesDroppedAfterRefusalForTesting += 1
            return
        }
        // The connection this frame came on, for a refusal that goes out after an await.
        let frame = RefusedFrame(generation: sessionToConnectionGeneration[sessionID])
        // Get handshake phase for this session
        let handshakePhase = sessionHandshakePhase[sessionID] ?? .awaitingJoin
        
        do {
            let transportMsg: TransportMessage
            
            // MARK: - Handshake Phase: JSON-only decoding
            if handshakePhase.decodesAsHandshake {
                // A join is small: a larger frame is refused before it is parsed, and the
                // session closed (#528's JSON decode cost; `HandshakeFrameLimit`).
                if let limit = maxHandshakeFrameBytes, message.count > limit {
                    await refuseOversizedHandshakeFrame(sessionID, bytes: message.count, limit: limit)
                    return
                }

                switch try Self.decodeHandshakeFrame(message, sessionID: sessionID, logger: logger) {
                case .empty:
                    await sendError(
                        to: sessionID,
                        refusing: frame,
                        code: .invalidJSON,
                        message: "Empty message received"
                    )
                    return
                case .notJSON:
                    // Non-JSON format during handshake not allowed
                    await sendError(
                        to: sessionID,
                        refusing: frame,
                        code: .invalidJSON,
                        message: "Handshake not completed. Only JSON-encoded join messages are accepted."
                    )
                    return
                case .message(let decoded):
                    transportMsg = decoded
                }
                
                // During handshake, only process join messages
                guard transportMsg.kind == .join else {
                    await sendError(
                        to: sessionID,
                        refusing: frame,
                        code: .joinSessionNotConnected,
                        message: "Not joined. Please send a join request first."
                    )
                    return
                }
                
            // MARK: - Post-Handshake: Use configured encoding
            } else {
                switch try Self.decodePostHandshakeFrame(message, codec: codec, sessionID: sessionID, logger: logger) {
                case .syncAck(let seq):
                    await forwardSyncAck(seq, sessionID: sessionID)
                    return
                case .message(let decoded):
                    transportMsg = decoded
                }
            }
            
            // MARK: - Message Routing
            switch transportMsg.kind {
            case .join:
                if case .join(let payload) = transportMsg.payload {
                    await handleJoinRequest(
                        requestID: payload.requestID,
                        landType: payload.landType,
                        landInstanceId: payload.landInstanceId,
                        sessionID: sessionID,
                        requestedPlayerID: payload.playerID,
                        deviceID: payload.deviceID,
                        metadata: payload.metadata,
                        frame: frame
                    )
                }
                
            default:
                // For all other messages, forward to bound TransportAdapter
                await forwardToTransportAdapter(message: message, sessionID: sessionID, transportMsg: transportMsg, frame: frame)
            }
        } catch {
            logger.error("Failed to decode message", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "error": .string("\(error)")
            ])
            await sendError(
                to: sessionID,
                refusing: frame,
                code: .invalidJSON,
                message: "Failed to decode message: \(error)"
            )
        }
    }
    
    // MARK: - Join Handling
    
    /// Handle a join request from a client.
    ///
    /// - Case A (landInstanceId provided): Join existing land, or create if allowed and doesn't exist
    /// - Case B (landInstanceId nil): Create new land
    ///
    /// The join is one attempt (`JoinAttempt`, #97, #99): the phase is `.joining` from the
    /// segment of the checks on, and every router write after an await first checks that the
    /// attempt is still current. A stale attempt (its session disconnected) writes nothing and
    /// sends nothing; only the adapter cleanup of an admission it may have caused is its own.
    private func handleJoinRequest(
        requestID: String,
        landType: String,
        landInstanceId: String?,
        sessionID: SessionID,
        requestedPlayerID: String?,
        deviceID: String?,
        metadata: [String: AnyCodable]?,
        frame: RefusedFrame
    ) async {
        // Validate session is connected
        guard let clientID = sessionToClient[sessionID] else {
            logger.warning("Join request from unknown session: \(sessionID.rawValue)")
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinSessionNotConnected,
                message: "Session not connected"
            )
            return
        }

        // One join at a time: a join in progress answers a second one with its own code.
        // A flipped attempt answers as joined (#867): the adapter flipped the join and sent the
        // JoinResponse, but the router's phase hasn't learned of it (before its admission is
        // recorded, or before its flip wait resumes). The session is bound since the attempt began.
        if case .joining(let attempt) = sessionHandshakePhase[sessionID], !attempt.end.isFlipped {
            logger.warning("Join request while a join is in progress: \(sessionID.rawValue)")
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinInProgress,
                message: "A join is already in progress"
            )
            return
        }

        // Check if already joined
        if sessionToBound[sessionID] != nil {
            logger.warning("Join request from already joined session: \(sessionID.rawValue)")
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinAlreadyJoined,
                message: "Already joined a land"
            )
            return
        }

        // An authenticated session joins as its token's player; on a land that authenticates
        // players, a session without a token can't name one (#209). Checked before any land is
        // looked up or created.
        if let rejection = TransportAdapter.joinIdentityRejection(
            requestedPlayerID: requestedPlayerID,
            authInfo: sessionToAuthInfo[sessionID],
            authenticatesPlayers: authenticatesPlayers
        ) {
            rejection.log(logger, sessionID: sessionID, requestedPlayerID: requestedPlayerID)
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinPlayerMismatch,
                message: rejection.message
            )
            return
        }

        // No member joins under the framework's own IDs (#1062). Checked before any land is
        // looked up or created.
        if let message = TransportAdapter.reservedSystemIDRejection(
            playerID: sessionToAuthInfo[sessionID]?.playerID ?? requestedPlayerID,
            sessionID: sessionID,
            clientID: clientID
        ) {
            logger.warning("Join refused: it would use an ID reserved for the server", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "clientID": .string(clientID.rawValue),
                "requestedPlayerID": .string(requestedPlayerID ?? ""),
                "reason": .string(message),
            ])
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinDenied,
                message: message
            )
            return
        }

        // The client must decode every state-update feature the server's frames use (path
        // indices): an old client would read them as hashes. Checked before any land is created.
        if let missing = StateUpdateFeatureNegotiation.missingStateUpdateFeatures(
            required: stateUpdateFeatures, metadata: metadata
        ) {
            logger.warning("Join request without required state-update features", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "missing": .string(missing.joined(separator: ","))
            ])
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinStateUpdateFeatureMissing,
                message: StateUpdateFeatureNegotiation.missingFeaturesMessage(missing),
                details: [
                    "required": AnyCodable(stateUpdateFeatures),
                    "missing": AnyCodable(missing)
                ]
            )
            return
        }

        // The attempt starts in the segment of the checks, before the first await.
        lastJoinAttempt += 1
        let attempt = lastJoinAttempt
        // The join budget runs from here, the join request (#104).
        var joinAttempt = JoinAttempt(number: attempt, requestID: requestID)
        if let budget = joinBudget {
            joinAttempt.deadline = .now + budget
            joinAttempt.timer = Task { [weak self] in
                guard (try? await safeTaskSleep(for: budget)) != nil, let router = self else { return }
                await router.joinBudgetExpired(sessionID: sessionID, attempt: attempt)
            }
        }
        setPhase(.joining(joinAttempt), for: sessionID)

        // Determine target landID
        let landID: LandID
        let container: LandContainer<State>
        do {
            guard let found = try await lookUpLand(landType: landType, landInstanceId: landInstanceId, sessionID: sessionID) else {
                // Not found, or creation not allowed: answered below if still current.
                guard isCurrent(sessionID, attempt: attempt) else { return }
                endAttempt(sessionID)
                let (code, message) = landInstanceId.map { (ErrorCode.joinRoomNotFound, "Land not found: \(LandID(landType: landType, instanceId: $0).rawValue)") }
                    ?? (ErrorCode.joinDenied, "Auto-creation of new lands is disabled. Please specify a landInstanceId to join an existing land.")
                await sendJoinError(requestID: requestID, sessionID: sessionID, refusing: frame, code: code, message: message)
                return
            }
            (landID, container) = found
        } catch {
            // Join-domain errors (room creation, replay load, etc.). A creation that met a
            // draining instance (or a manager shutdown) throws a JoinError: answer it like a
            // keeper's join error, so `landShuttingDown` stays a retryable JOIN_DENIED here too.
            guard isCurrent(sessionID, attempt: attempt) else { return }
            endAttempt(sessionID)
            let (errorCode, errorMessage) = (error as? UnservedLandType).map { (ErrorCode.joinLandTypeNotFound, "Land type not served: \($0.landType)") }
                ?? (error as? JoinError).map(AdapterErrorMapping.joinErrorResponse)
                ?? (ErrorCode.joinRoomNotFound, "\(error)")
            await sendJoinError(requestID: requestID, sessionID: sessionID, refusing: frame.unlessServerCaused(error), code: errorCode, message: errorMessage)
            if let unserved = error as? UnservedLandType {
                // A client's bad input, not a server failure.
                logger.warning("Join refused: land type not served", metadata: [
                    "sessionID": .string(sessionID.rawValue),
                    "landType": .string(unserved.landType)
                ])
                return
            }
            logger.error("Join failed (land creation or replay load)", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "error": .string("\(error)")
            ])
            return
        }
        await holds.at(.afterLand)

        // A session that disconnected during the lookup gets no binding (a land created only
        // for it has no players, and its destroy-when-empty timer removes it).
        guard isCurrent(sessionID, attempt: attempt) else { return }
        // A shutdown started (#351): no binding, in this segment, so every session bound
        // before is in `closeSessionsForShutdown`'s snapshot.
        if isShuttingDown {
            endAttempt(sessionID)
            let (code, message) = AdapterErrorMapping.joinErrorResponse(.landShuttingDown)
            await sendJoinError(requestID: requestID, sessionID: sessionID, refusing: nil, code: code, message: message)
            return
        }
        // The instance is being stopped (#102): no binding, in this segment, so every session
        // bound to it before is in `closeSessions(boundTo:)`'s snapshot.
        if closingEpochs.contains(container.epoch) {
            endAttempt(sessionID)
            let (code, message) = AdapterErrorMapping.joinErrorResponse(.landShuttingDown)
            await sendJoinError(requestID: requestID, sessionID: sessionID, refusing: nil, code: code, message: message)
            return
        }
        // The land's own list: it can hold more than the configured one (`rowAddressing`, which
        // only the land's adapter knows to be in effect). Checked before any binding or admission;
        // a land created for this join is left to its destroy-when-empty.
        let landFeatures = container.transportAdapter.stateUpdateFeatures
        if landFeatures != stateUpdateFeatures,
           let missing = StateUpdateFeatureNegotiation.missingStateUpdateFeatures(required: landFeatures, metadata: metadata) {
            endAttempt(sessionID)
            logger.warning("Join request without the land's required state-update features", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "landID": .string(landID.rawValue),
                "missing": .string(missing.joined(separator: ","))
            ])
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinStateUpdateFeatureMissing,
                message: StateUpdateFeatureNegotiation.missingFeaturesMessage(missing),
                details: [
                    "required": AnyCodable(landFeatures),
                    "missing": AnyCodable(missing)
                ]
            )
            return
        }
        // Bind the session to this instance, so a disconnect from here on is forwarded to its
        // adapter, even after the ID is detached or stored again (#390).
        let adapter = container.transportAdapter
        sessionToBound[sessionID] = BoundLand(landID: landID, epoch: container.epoch, adapter: adapter)
        if case .joining(var bound) = sessionHandshakePhase[sessionID] {
            bound.boundAdapter = adapter
            sessionHandshakePhase[sessionID] = .joining(bound)
        }

        // Prepare PlayerSession using shared helper from TransportAdapter
        let jwtAuthInfo = sessionToAuthInfo[sessionID]
        let connectionGeneration = sessionToConnectionGeneration[sessionID]
        // The router heard this connection's connect, so its value is the session's
        // authentication, nil included: no fallback to what the adapter cached for the ID,
        // which can still be an earlier connection's until its forwarded disconnect runs (#1159).
        let playerSession = await adapter.preparePlayerSession(
            sessionID: sessionID,
            clientID: clientID,
            requestedPlayerID: requestedPlayerID,
            deviceID: deviceID,
            metadata: metadata,
            authInfo: jwtAuthInfo,
            fallsBackToCachedAuthInfo: false
        )

        // The JoinResponse, built by the adapter from the final playerID and slot. On the
        // in-turn path it is a frame of the join's flip (#69), sent after OnJoin in the commit
        // of a sync phase, directly before the session's firstSync. JSON, as in the handshake.
        let encoding = await adapter.getMessageEncoding()
        // The land's list (the adapter's effective one, checked above).
        let features = adapter.stateUpdateFeatures
        let encode: @Sendable (TransportMessage) throws -> Data = joinResponseEncoderForTesting ?? {
            try TransportEncodingConfig.json.makeMessageEncoder().encode($0)
        }
        let joinResponse: @Sendable (PlayerID, Int32) throws -> Data = { playerID, playerSlot in
            let response = TransportMessage.joinResponse(
                requestID: requestID,
                success: true,
                landType: landID.landType,
                landInstanceId: landID.instanceId,
                landID: landID.rawValue,
                playerID: playerID.rawValue,
                playerSlot: playerSlot,
                encoding: encoding,
                reason: nil,
                stateUpdateFeatures: features.isEmpty ? nil : features
            )
            return try encode(response)
        }
        await holds.at(.beforeAdmit)

        // A stale attempt isn't admitted: its admission could supersede the player's newer
        // connection (another SessionID that joined meanwhile), which no cleanup undoes.
        guard isCurrent(sessionID, attempt: attempt) else { return }

        // Forward to TransportAdapter for CanJoin/OnJoin handling. `admitJoin` returns after the
        // admission. A join that completes in a turn (#69) is answered at its flip from the
        // attempt's mailbox (`flipEnded`, #546 B3-3c), so this handler returns and the session's next frames
        // reach the adapter, which defers them until after OnJoin. That the next frame can't
        // arrive before the admission relies on serial per-session delivery: the NIO server
        // awaits each frame's `onMessage` before the next.
        // The attempt's end, handed to the adapter: the `inserted` mark is read from this
        // object after the await, not from a lookup by session ID.
        let admissionEnd = attemptEnd(sessionID)
        // Sent by the adapter with the 4017 close if a newer join supersedes this one after its
        // admission (#1443): the adapter decides that close, so the frame goes in its element.
        admissionEnd?.setSupersededAnswer(joinErrorData(requestID: requestID, code: .joinDenied, message: "Join superseded by a newer join of the player"))
        // And with the 4018 close if the host removes the player's entry after the admission (#1069).
        admissionEnd?.setRemovedAnswer(joinErrorData(requestID: requestID, code: .joinDenied, message: "Join ended: the host removed the player from the land"))
        let admission: Result<TransportAdapter.JoinResult?, any Error>
        do {
            admission = .success(try await adapter.admitJoin(
                playerSession: playerSession,
                clientID: clientID,
                sessionID: sessionID,
                authInfo: jwtAuthInfo,
                connectionGeneration: connectionGeneration,
                joinResponse: joinResponse,
                joinAttempt: attempt,
                joinDeadline: joinDeadline(sessionID),
                attemptEnd: admissionEnd
            ))
        } catch {
            admission = .failure(error)
        }
        await holds.at(.afterAdmit)

        guard isCurrent(sessionID, attempt: attempt) else {
            // The session disconnected after the check above, while the admission was on its
            // way. Its forwarded disconnect may have reached the adapter before this admission
            // was queued, as a no-op: the admission is then this join's to undo, whatever its
            // outcome. Idempotent, so a disconnect that came after the admission makes it a
            // no-op. With this attempt's connection generation: a later connection that
            // admitted under the same ID keeps its membership (#945).
            await adapter.onDisconnect(sessionID: sessionID, clientID: clientID, generation: connectionGeneration)
            // The stale attempt arms no flip answer, so nothing else forgets its flip waiter,
            // which the disconnect resolved (#1346 S1).
            // Its owed answer too, frameless and by identity: with a later connection
            // registered under the ID, the disconnect above leaves the adapter's state, this
            // attempt's obligation included (#546 B3-3d §R6.2, transitional until PR 1c).
            // On in-turn paths the take finds nothing: a later connection's in-turn admission
            // registers its own answer over this one. It settles two other cases, where the
            // disconnect above returns without touching the adapter's state: a later
            // connection registered through the router's non-in-turn path (no waiter of its
            // own), and a later connection's join refused before its admission while its live
            // record carries the newer generation. Replaced by PR 1c's cell 4b operation.
            if let admissionEnd {
                _ = await adapter.takeRouterAnswer(sessionID, attemptEnd: admissionEnd)
                await adapter.forgetFlipWaiter(sessionID, attemptEnd: admissionEnd)
            }
            return
        }

        switch admission {
        case .success(let joinResult?) where joinResult.completedInTurn:
            // JoinResponse and firstSync are sent in the flip.
            // Admitted in the keeper's turn, within the budget or after it ran out once the
            // keeper's join had started (the timer then left the attempt here): the flip waiter
            // has what is left of the budget, possibly none (#104), so the router's timer stops
            // here.
            let admitted = AdmittedJoin(landID: landID, requestID: requestID, adapter: adapter)
            // The same mailbox the admission got: the adapter marks the flip on it (#867).
            var admittedAttempt = JoinAttempt(number: attempt, admitted: admitted, requestID: requestID)
            if let end = attemptEnd(sessionID) { admittedAttempt.end = end }
            setPhase(.joining(admittedAttempt), for: sessionID)
            let playerID = joinResult.playerID
            // No task waits for the flip (#546 B3-3c): the adapter tells the attempt's mailbox
            // how the flip ended, and the router answers in a segment of its own. Counted
            // before it is armed, so a test that waits for no pending flip can't run between
            // the arming and the answer (#555).
            guard let end = admissionEnd else {
                // An admission with no mailbox can't be in turn: the router hands one to each.
                assertionFailure("an in-turn admission without its attempt's mailbox")
                break
            }
            pendingFlipWaits += 1
            end.armFlipEnd { [weak self] outcome in
                Task { await self?.flipEnded(outcome, attempt: attempt, end: end, admitted, sessionID: sessionID, clientID: clientID, playerID: playerID) }
            }

        case .success(let joinResult?):
            // IMPORTANT: Send JoinResponse FIRST, then StateSnapshot
            // This ensures client knows join succeeded before receiving state
            // Note: initialSyncingPlayers is managed by syncStateForNewPlayer via withInitialSync

            // 1. Send join response with landType, instanceId, playerSlot, and encoding
            await holds.at(.sendingJoinResponse)
            await sendJoinResponse(
                requestID: requestID,
                sessionID: sessionID,
                success: true,
                landType: landID.landType,
                landInstanceId: landID.instanceId,
                landID: landID.rawValue,
                playerID: joinResult.playerID.rawValue,
                playerSlot: joinResult.playerSlot,
                encoding: encoding,
                stateUpdateFeatures: features.isEmpty ? nil : features,
                via: adapter
            )
            await holds.at(.joinResponseSent)
            // The session may have disconnected while the response was sent: its forwarded
            // disconnect, queued after the admission, cleans the adapter up.
            guard isCurrent(sessionID, attempt: attempt) else { return }

            // Complete handshake: transition to joined state AFTER sending joinResponse
            // This ensures joinResponse is sent using JSON encoding (handshake phase)
            setPhase(.joined, for: sessionID)

            // 2. Send initial state snapshot AFTER JoinResponse
            // syncStateForNewPlayer automatically manages initialSyncingPlayers via withInitialSync
            await holds.at(.sendingInitialSync)
            await adapter.syncStateForNewPlayerNotInTurn(playerID: joinResult.playerID, sessionID: joinResult.sessionID)

            logger.info("Join successful: session=\(sessionID.rawValue), landID=\(landID.rawValue), playerID=\(joinResult.playerID.rawValue)")

        case .success(nil) where admissionEnd?.isAnsweredByClose == true:
            // The server closed this connection before the join's registration, and the close
            // was the answer (#1097, I1): no second error, and the frame isn't counted. Still a
            // refused session until its disconnect, as every final answer leaves it (#912).
            endAttempt(sessionID)
            refusedSessions.insert(sessionID)
            logger.info("Join ended by the session's close: session=\(sessionID.rawValue)")

        case .success(nil):
            // Refused because the budget ran out, or denied, while the budget's timeout waits for
            // the adapter's answer: that timeout answers it (`joinBudgetExpired`).
            if leaveAnswerToExpiry(sessionID, code: .joinDenied, message: "Join denied") {
                await holds.at(.admissionLeftToExpiry)
                return
            }
            // Join denied
            joinsDeniedForTesting += 1
            endAttempt(sessionID)
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame,
                code: .joinDenied,
                message: "Join denied"
            )
            logger.warning("Join denied: session=\(sessionID.rawValue)")

        case .failure(let flipFailure as JoinFlipError):
            // The admission ended before the join's end registered it, and what ended it is the
            // join's answer (a teardown: the land is closing; a supersede; a flip timeout or an
            // overflow). Before the hand-off to the budget's expiry below: the expiry would
            // send the answer with no connection generation, and on the flip's own path an
            // admitted join is never handed to it.
            await answerFlipFailure(flipFailure, requestID: requestID, adapter: adapter, sessionID: sessionID, clientID: clientID, attemptEnd: admissionEnd)

        case .failure(let error):
            let (errorCode, errorMessage) = (error as? JoinError).map(AdapterErrorMapping.joinErrorResponse)
                ?? (ErrorCode.joinDenied, "\(error)")
            // As for no join: the budget's timeout, waiting for the adapter, answers it.
            let superseded: Bool
            if case .superseded? = error as? JoinError { superseded = true } else { superseded = false }
            let voided = Self.cancelVoidedBeforeInsert(error, inserted: admissionEnd?.isInserted)
            if leaveAnswerToExpiry(sessionID, code: errorCode, message: errorMessage, superseded: superseded, voided: voided) {
                logger.error("Join failed: session=\(sessionID.rawValue), error=\(error)")
                return
            }
            // The budget's timeout cancelled this join in the keeper and has returned: a join
            // the cancel voided is the timeout's to answer, here.
            if voided, case .joining(let current) = sessionHandshakePhase[sessionID], current.budgetCancelled {
                await answerJoinBudgetTimeout(sessionID, requestID: requestID, landID: landID, via: adapter)
                return
            }
            if superseded {
                await answerSupersededJoin(sessionID, requestID: requestID, code: errorCode, message: errorMessage, via: adapter)
                return
            }
            endAttempt(sessionID)
            await sendJoinError(
                requestID: requestID,
                sessionID: sessionID,
                refusing: frame.unlessServerCaused(error),
                code: errorCode,
                message: errorMessage
            )
            logger.error("Join failed: session=\(sessionID.rawValue), error=\(error)")
        }
    }

    /// A join for a land type the registry doesn't serve (#1490): thrown before any creation.
    private struct UnservedLandType: Error {
        let landType: String
    }

    /// The registry's definition for `landType`, checked before a creation: the land type is
    /// the one the client's join frame names, and the registry may not serve it (#1490).
    private func servedDefinition(landType: String, landID: LandID) throws -> LandDefinition<State> {
        guard let definition = landTypeRegistry.definition(servedFor: landType, landID: landID) else {
            throw UnservedLandType(landType: landType)
        }
        return definition
    }

    /// The land a join goes to: an existing one, or a new one where creation is allowed. `nil`
    /// when it doesn't exist and may not be created. Throws `UnservedLandType` before creating a
    /// land of a type the registry doesn't serve.
    private func lookUpLand(landType: String, landInstanceId: String?, sessionID: SessionID) async throws -> (LandID, LandContainer<State>)? {
        if let instanceId = landInstanceId {
            // Case A: Join existing land, or create if allowed and doesn't exist
            let landID = LandID(landType: landType, instanceId: instanceId)
            if let existing = await landManager.liveLand(landID: landID) {
                logger.info("Join existing land: \(landID.rawValue)")
                return (landID, existing)
            }
            // No live instance: a draining one or a creation in flight is the manager's
            // single-flight's to answer, not a bare map read (#1215).
            guard allowAutoCreateOnJoin else {
                // Auto-create is not allowed (secure default): a creation in flight is waited
                // for; a draining instance's keeper refuses the join.
                if let pending = try await landManager.landForJoinWithoutCreation(landID: landID) {
                    logger.info("Join existing land: \(landID.rawValue)")
                    return (landID, pending)
                }
                logger.warning("Land not found: \(landID.rawValue)")
                return nil
            }
            // A draining instance counts as absent: the join gets the fresh instance, created
            // once that destruction has finished (`getOrCreateLand`).
            // Land doesn't exist, but auto-create is allowed (for demo/testing)
            let container = try await landManager.getOrCreateLand(
                landID: landID,
                definition: try servedDefinition(landType: landType, landID: landID),
                initialState: landTypeRegistry.initialStateFactory(landType, landID),
                metadata: [:]
            )
            logger.info("Land auto-created and joined (allowAutoCreateOnJoin=true)", metadata: [
                "landID": .string(landID.rawValue),
                "landType": .string(landType),
                "sessionID": .string(sessionID.rawValue)
            ])
            return (landID, container)
        }

        // Case B: Create new land with auto-generated instanceId
        // SECURITY: Check allowAutoCreateOnJoin before creating new land
        guard allowAutoCreateOnJoin else {
            logger.warning("Join request without instanceId rejected (allowAutoCreateOnJoin=false)", metadata: [
                "landType": .string(landType),
                "sessionID": .string(sessionID.rawValue)
            ])
            return nil
        }
        let landID = LandID.generate(landType: landType)
        let container = try await landManager.getOrCreateLand(
            landID: landID,
            definition: try servedDefinition(landType: landType, landID: landID),
            initialState: landTypeRegistry.initialStateFactory(landType, landID),
            metadata: [:]
        )
        // Note: LandManager already logs "Created new land", so we just log the join context here
        logger.info("New land created and joined", metadata: [
            "landID": .string(landID.rawValue),
            "landType": .string(landType),
            "sessionID": .string(sessionID.rawValue)
        ])
        return (landID, container)
    }

    /// Whether `attempt` is still the session's join in progress: the ticket check every router
    /// write after one of the join's awaits makes (`JoinAttempt`).
    private func isCurrent(_ sessionID: SessionID, attempt: UInt64) -> Bool {
        guard case .joining(let current) = sessionHandshakePhase[sessionID] else { return false }
        return current.number == attempt
    }

    /// Ends the session's current join attempt without a join: unbound, awaiting a join again.
    /// Called only in a segment that checked `isCurrent`.
    private func endAttempt(_ sessionID: SessionID) {
        sessionToBound.removeValue(forKey: sessionID)
        setPhase(.awaitingJoin, for: sessionID)
    }

    /// The current attempt's `JoinAttemptEnd` (#242), passed to its admission.
    private func attemptEnd(_ sessionID: SessionID) -> JoinAttemptEnd? {
        guard case .joining(let current) = sessionHandshakePhase[sessionID] else { return nil }
        return current.end
    }

    /// The current attempt's budget deadline (#104), passed to the admission for its flip wait.
    private func joinDeadline(_ sessionID: SessionID) -> ContinuousClock.Instant? {
        guard case .joining(let current) = sessionHandshakePhase[sessionID] else { return nil }
        return current.deadline
    }

    /// The join budget ran out (#104). Acts only on the session's current attempt, before the
    /// router saw its admission: an attempt the router saw admitted is left to its flip waiter,
    /// which has what is left of the budget, and an ended or replaced one to whoever ended it.
    ///
    /// - **During the land lookup** (unbound): in the segment of that check, the attempt ends
    ///   and the error, the session's last frame, goes out with the close behind it.
    /// - **Bound, waiting for admission:** where the admission is, is the adapter's to say
    ///   (`endJoinBeforeAdmission`), in one segment of its own. One not started is ended there
    ///   (refused when it runs, the error sent as the last frame) and the attempt then ends
    ///   here. One already in the keeper's join, or done, is left alone, and so is the attempt:
    ///   the join's handler goes on with its outcome. While the router waits for that answer
    ///   the attempt is `expiring`, so a refused admission's handler doesn't answer it.
    ///
    /// A retry is a new session.
    private func joinBudgetExpired(sessionID: SessionID, attempt: UInt64) async {
        await holds.at(.joinBudgetExpired)
        // Same segment as the check (tests: the check has run once this counts it).
        joinBudgetChecksForTesting += 1
        guard case .joining(var current) = sessionHandshakePhase[sessionID],
              current.number == attempt, current.admitted == nil
        else { return }
        // This runs on the timer's task: drop it from the attempt, so the phase changes below
        // don't cancel the task they run on (the closes they start would inherit it).
        current.timer = nil
        sessionHandshakePhase[sessionID] = .joining(current)
        let errorData: (JoinTimeoutPhase) -> Data? = { [requestID = current.requestID] phase in
            self.joinErrorData(requestID: requestID, code: .joinDenied, message: phase.message)
        }
        guard let adapter = current.boundAdapter else {
            // As the adapter's writer sends a final frame: the frame, stamped with the
            // session's connection, then the close behind it.
            let generation = sessionToConnectionGeneration[sessionID]
            endAttempt(sessionID)
            noteJoinTimedOut(.landLookup, sessionID: sessionID, landID: nil)
            if let data = errorData(.landLookup) {
                lookupTimeoutFramesForTesting += 1
                await transport.sendSessionFrames([SessionFrame(data: data, sessionID: sessionID, connectionGeneration: generation, kind: .text)])
            }
            await transport.closeSessionAfterQueuedFrames(sessionID, generation: generation)
            return
        }
        let landID = sessionToBound[sessionID]?.landID
        current.expiring = true
        sessionHandshakePhase[sessionID] = .joining(current)
        let answer = await adapter.answerJoinBudget(
            sessionID,
            finalFrame: errorData(.admission).map { EncodedFrame(data: $0, kind: .text) },
            attemptEnd: current.end,
            connectionGeneration: sessionToConnectionGeneration[sessionID]
        )
        let ended = answer == .ended
        await holds.at(.joinBudgetAdmissionAnswered)
        guard case .joining(var after) = sessionHandshakePhase[sessionID], after.number == attempt else {
            // Ended meanwhile (a disconnect): its own cleanup reached the adapter.
            if ended {
                noteJoinTimedOut(.admission, sessionID: sessionID, landID: landID)
                await holds.at(.joinBudgetTimeoutCounted)
            }
            return
        }
        guard ended else {
            // Admitted, or in the keeper's join: the handler goes on with its outcome. A denial
            // it already returned with is answered here, as the handler would have.
            guard let unanswered = after.unanswered else {
                after.expiring = false
                // The join was cancelled in the keeper and its handler hasn't returned: the
                // handler answers the timeout if the cancel voided the join. Not for a join the
                // handler moved to admitted while this timer was suspended.
                if answer == .cancelled, after.admitted == nil { after.budgetCancelled = true }
                sessionHandshakePhase[sessionID] = .joining(after)
                await holds.at(.joinBudgetLeftToHandler)
                return
            }
            if unanswered.superseded {
                await answerSupersededJoin(sessionID, requestID: after.requestID, code: unanswered.code, message: unanswered.message, via: adapter)
                return
            }
            // The handler came first with a join voided before its insert, and this call is
            // what cancelled it: the budget's timeout. After any other answer of the adapter
            // the handler's own error is answered below, as before (a resolver's own failure
            // can be a cancellation too).
            if answer == .cancelled, unanswered.voided {
                await answerJoinBudgetTimeout(sessionID, requestID: after.requestID, landID: landID, via: adapter)
                return
            }
            endAttempt(sessionID)
            // Answered from the deadline's timer, not in the frame's handling: not counted (an
            // uncounted refusal errs toward the client).
            await sendJoinError(requestID: after.requestID, sessionID: sessionID, refusing: nil, code: unanswered.code, message: unanswered.message)
            return
        }
        endAttempt(sessionID)
        noteJoinTimedOut(.admission, sessionID: sessionID, landID: landID)
        await holds.at(.joinBudgetTimeoutCounted)
    }

    /// The answer to a join the budget's timeout cancelled in the keeper before its insert
    /// (#1097, I1): the timeout's error as the session's last frame, with the close behind it,
    /// and the timeout counted. As the router's other final answers: the attempt is ended and
    /// the close decision recorded in the segment that read the connection. Called in a
    /// segment that checked the attempt is current, by the handler or by the timer, whichever
    /// has the answer.
    private func answerJoinBudgetTimeout(_ sessionID: SessionID, requestID: String, landID: LandID?, via adapter: TransportAdapter) async {
        let connectionGeneration = sessionToConnectionGeneration[sessionID]
        endAttempt(sessionID)
        refusedSessions.insert(sessionID)
        noteJoinTimedOut(.admission, sessionID: sessionID, landID: landID)
        if let errorData = joinErrorData(requestID: requestID, code: .joinDenied, message: JoinTimeoutPhase.admission.message) {
            await adapter.sendFinalFrameAndClose(errorData, kind: .text, to: sessionID, generation: connectionGeneration)
        } else {
            await transport.closeSession(sessionID, with: .normal, generation: connectionGeneration)
        }
    }

    /// Whether a join's failure is a cancel that voided it before its insert: a cancellation
    /// (bare, or the one a resolver's failure wraps) and no `inserted` mark on the attempt.
    /// Neither alone says so: a resolver can fail with a cancellation after the insert. With no
    /// attempt end to read the mark from, never.
    static func cancelVoidedBeforeInsert(_ error: any Error, inserted: Bool?) -> Bool {
        guard inserted == false else { return false }
        return error is CancellationError || ResolverExecutionError.isCancellation(error)
    }

    /// When the session's attempt is `expiring`, records the error its handler would answer
    /// with and returns true: the budget's timeout answers it (`joinBudgetExpired`), so the
    /// client gets one answer. Called only in a segment that checked `isCurrent`.
    private func leaveAnswerToExpiry(_ sessionID: SessionID, code: ErrorCode, message: String, superseded: Bool = false, voided: Bool = false) -> Bool {
        guard case .joining(var current) = sessionHandshakePhase[sessionID], current.expiring else { return false }
        current.unanswered = (code, message, superseded, voided)
        sessionHandshakePhase[sessionID] = .joining(current)
        return true
    }

    /// A join superseded by a newer join of its player (#860): during its OnJoin resolvers, or at
    /// its kick, by the fence (`JoinError.superseded`). It is answered by its handler or by the
    /// budget's timer that the handler left the answer to: the error is the session's last
    /// frame, with the supersede's 4017 close behind it, as on the flip-stage supersede (#861),
    /// so the client doesn't rejoin into a kick loop. Called in a segment that checked the
    /// attempt is current. The connection is read here, in that segment, so the frame and the
    /// close can't reach a later connection under the same ID (#911); the session's close
    /// decision is recorded in it too (#912), so every later frame is dropped until the close
    /// is reported. Not counted against the refused-frame budget: the server caused it.
    private func answerSupersededJoin(
        _ sessionID: SessionID,
        requestID: String,
        code: ErrorCode,
        message: String,
        via adapter: TransportAdapter
    ) async {
        let connectionGeneration = sessionToConnectionGeneration[sessionID]
        endAttempt(sessionID)
        refusedSessions.insert(sessionID)
        if let errorData = joinErrorData(requestID: requestID, code: code, message: message) {
            await adapter.sendFinalFrameAndClose(errorData, kind: .text, to: sessionID, generation: connectionGeneration, close: .superseded)
        } else {
            await transport.closeSession(sessionID, with: .superseded, generation: connectionGeneration)
        }
        logger.info("Join superseded by a newer join of the player: session=\(sessionID.rawValue)")
    }

    private func noteJoinTimedOut(_ phase: JoinTimeoutPhase, sessionID: SessionID, landID: LandID?) {
        joinTimeoutMetrics.noteTimedOut(phase)
        logger.warning("Join timed out", metadata: [
            "sessionID": .string(sessionID.rawValue),
            "phase": .string(phase.phrase),
            "landID": .string(landID?.rawValue ?? "-"),
        ])
    }

    /// The answer to an in-turn join's flip (#69), run when the adapter tells the attempt's
    /// mailbox how the flip ended (#546 B3-3c); no task waits for the flip. Every write here
    /// happens in a segment that first checks the attempt is still current: a session that
    /// disconnected meanwhile is left alone, since its own disconnect already cleaned the
    /// adapter up.
    private func flipEnded(
        _ outcome: Result<Void, JoinFlipError>, attempt: UInt64, end: JoinAttemptEnd, _ pending: AdmittedJoin,
        sessionID: SessionID, clientID: ClientID, playerID: PlayerID
    ) async {
        // On every exit, the error sends below included.
        defer { flipWaitEnded() }
        await holds.at(.flipEnded)
        // The adapter drops the waiter the outcome came from, as its `awaitJoined` did.
        await pending.adapter.forgetFlipWaiter(sessionID, attemptEnd: end)
        switch outcome {
        case .success:
            await holds.at(.flipWaitResumed)
            // The phase lags the flip: the join check reads the attempt's mailbox for that (#867).
            guard isCurrent(sessionID, attempt: attempt) else { return }
            setPhase(.joined, for: sessionID)
            logger.info("Join successful: session=\(sessionID.rawValue), landID=\(pending.landID.rawValue), playerID=\(playerID.rawValue)")
        case .failure(let failure):
            guard isCurrent(sessionID, attempt: attempt) else { return }
            await answerFlipFailure(failure, requestID: pending.requestID, adapter: pending.adapter, sessionID: sessionID, clientID: clientID, attemptEnd: end)
        }
    }

    /// Answers a join whose flip failed: every arm of the failure, with the connection the
    /// failure is about. Called in a segment that checked the attempt is current, by the flip's
    /// answer (`flipEnded`) and by the join's handler when the admission itself throws the
    /// failure: an admission that ended between the keeper's admitting step and the join's end
    /// (#1097, I1) is answered with what ended it, as the flip's waiter would have answered.
    private func answerFlipFailure(
        _ failure: JoinFlipError, requestID: String, adapter: TransportAdapter, sessionID: SessionID, clientID: ClientID,
        attemptEnd: JoinAttemptEnd?
    ) async {
        // The connection this failure is about, read in the segment of the check: the final
        // frame's close below must not reach a later connection under the same ID. A supersede
        // before it removes the adapter's own record of the generation (#911).
        let connectionGeneration = sessionToConnectionGeneration[sessionID]
        // Same segment as the check: unbind, so the disconnect the close causes doesn't reach
        // the adapter again; the cases below clean it up themselves.
        endAttempt(sessionID)
        // A failure that closes the session (below, or the supersede's 4017) is the session's
        // close decision, and the router must see it in this segment (#912): `endAttempt` puts
        // the session back in the handshake, where each later frame would be refused and
        // counted, and the budget's 1008 would overtake the error still in the writer. As for a
        // refused session, every later frame is dropped until the close is reported.
        if failure.closesSession {
            refusedSessions.insert(sessionID)
        }
        await holds.at(.flipFailed)
        logger.warning(failure == .timeout ? "Join timed out" : "Join failed before it completed", metadata: [
            "sessionID": .string(sessionID.rawValue),
            "reason": .string("\(failure)"),
            "phase": .string(failure == .timeout ? JoinTimeoutPhase.flip.phrase : "-"),
        ])
        if case .timeout = failure { joinTimeoutMetrics.noteTimedOut(.flip) }
        switch failure {
        case .disconnected:
            // The client is gone.
            break
        case .superseded, .removedByHost:
            // A newer join of the player replaced this session, or the host removed its player
            // (#1069). The adapter decided that 4017 or 4018 close and sent this join's
            // JOIN_DENIED ahead of it, in one writer element (`JoinAttemptEnd.supersededAnswer`,
            // `removedAnswer`, #1443): the transport drops the session when it runs that close,
            // so a frame sent from here would be lost.
            break
        case .landClosed:
            // The router owns this answer: it takes the owed answer first, so an owner that
            // answered meanwhile (a supersede, a close, the disconnect) leaves it unsent
            // (#546 B3-3d §R6.2). The error doesn't close the session. Its frame and its
            // destination are fixed before the take's hop: `endAttempt` above lets the client
            // retry on this connection, and a retry admitted meanwhile must not get this
            // refusal through its writer or its encoder. So it goes to this connection's
            // generation only, JSON as for a session in the handshake.
            let errorData = joinErrorData(requestID: requestID, code: .joinDenied, message: "Land is shutting down, retry the join")
            if let attemptEnd, !(await adapter.takeRouterAnswer(sessionID, attemptEnd: attemptEnd)) { break }
            await holds.at(.landClosedTaken)
            guard let errorData else {
                // The encoding failed: the close alone, as the final frame's fallback does.
                await transport.closeSession(sessionID, with: .normal, generation: connectionGeneration)
                break
            }
            await transport.sendSessionFrames([
                SessionFrame(data: errorData, sessionID: sessionID, connectionGeneration: connectionGeneration, kind: .text)
            ])
        case .timeout, .onJoinFailed, .eventOverflow, .inboundOverflow, .notAttached:
            let (code, message): (ErrorCode, String) = switch failure {
            case .timeout: (.joinDenied, JoinTimeoutPhase.flip.message)
            case .eventOverflow: (.joinEventOverflow, "Too many events were held for the joining session")
            case .inboundOverflow: (.joinInboundOverflow, "Too many frames were sent before the join completed")
            default: (.joinDenied, "Join failed")
            }
            // The error is the session's last frame: it goes through the adapter's writer with
            // the close behind it, so the close can't overtake it (handed to the connection
            // within `JoinFlipConfig.finalFrameCloseTimeout`).
            if let errorData = joinErrorData(requestID: requestID, code: code, message: message) {
                await adapter.sendFinalFrameAndClose(errorData, kind: .text, to: sessionID, generation: connectionGeneration, attemptEnd: attemptEnd)
            } else {
                // The encoding failed: the close alone, still only for the answer's owner.
                var owns = true
                if let attemptEnd { owns = await adapter.takeRouterAnswer(sessionID, attemptEnd: attemptEnd) }
                if owns { await transport.closeSession(sessionID, with: .normal, generation: connectionGeneration) }
            }
            // The adapter's cleanup (membership, slot, joining record, and the keeper's player
            // through `keeper.leave`) runs here, through its membership queue: the session is
            // unbound above, so the disconnect the close causes doesn't reach the adapter. A
            // retry is a new session. With the connection's generation: a later connection the
            // adapter registered under the ID keeps its state (#911).
            await adapter.onDisconnect(sessionID: sessionID, clientID: clientID, generation: connectionGeneration)
        }
        await holds.at(.flipFailureHandled)
    }

    /// Tests: how many of the session's handshake frames were refused and counted. A join
    /// error the server caused must not count against the connection, and the count has no
    /// other reader short of the close it ends in.
    func refusedHandshakeFramesForTesting(_ sessionID: SessionID) -> Int { refusedHandshakeFrames[sessionID, default: 0] }

    /// Whether the session's in-turn join is admitted and waiting for its flip (tests).
    func isJoinPending(_ sessionID: SessionID) -> Bool {
        guard case .joining(let attempt) = sessionHandshakePhase[sessionID] else { return false }
        return attempt.admitted != nil
    }

    /// Whether the session has a join in progress, admitted or not (tests).
    func isJoining(_ sessionID: SessionID) -> Bool {
        guard case .joining = sessionHandshakePhase[sessionID] else { return false }
        return true
    }

    /// Whether the router holds a handshake phase for the session (tests): none after its
    /// disconnect.
    func hasHandshakePhase(_ sessionID: SessionID) -> Bool {
        sessionHandshakePhase[sessionID] != nil
    }

    /// Whether the session's handshake phase is `.joined` (tests).
    func isJoinedPhaseForTesting(_ sessionID: SessionID) -> Bool {
        if case .joined = sessionHandshakePhase[sessionID] { return true }
        return false
    }

    /// A frame over the pre-join limit (`HandshakeFrameLimit`): the session is refused, with
    /// an error saying so and a 1009 close (`refuseHandshakeSession`).
    private func refuseOversizedHandshakeFrame(_ sessionID: SessionID, bytes: Int, limit: Int) async {
        logger.warning("Frame before join over the limit; closing the session", metadata: [
            "sessionID": .string(sessionID.rawValue),
            "bytes": .string("\(bytes)"),
            "limit": .string("\(limit)")
        ])
        let payload = ErrorPayload(
            code: .invalidMessageFormat,
            message: "Frame of \(bytes) bytes before join is over the \(limit)-byte limit"
        )
        let data = try? TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.error(payload))
        await refuseHandshakeSession(sessionID, errorData: data, kind: .text, close: .handshakeFrameTooBig)
    }

    /// Counts a refused frame of a session that hasn't been admitted, in the segment that
    /// refused it (`maxRefusedHandshakeFrames`). Returns whether it is over the budget: the
    /// caller then refuses the session with this frame's error (`refuseHandshakeSession`) in
    /// the same segment. Only while the frame's connection is still the session's (its
    /// generation is the ticket): a session no longer connected, or connected again under the
    /// same ID, isn't counted or refused for an old connection's frame.
    private func countRefusedHandshakeFrame(_ sessionID: SessionID, frame: RefusedFrame) -> Bool {
        guard let budget = maxRefusedHandshakeFrames,
              sessionToClient[sessionID] != nil,
              sessionToConnectionGeneration[sessionID] == frame.generation else { return false }
        let count = refusedHandshakeFrames[sessionID, default: 0] + 1
        refusedHandshakeFrames[sessionID] = count
        return count > budget
    }

    /// Refuses a session before its join is admitted: the error `errorData`, then `close`.
    ///
    /// In this segment, before any await, the session's router state goes as on a disconnect:
    /// the session is unbound, `refusedSessions` drops every later frame, so nothing the client
    /// sends next can join, and a join attempt in progress ends. That stops a join not yet in
    /// the keeper. A join already in the keeper's join is cut too, while it is before its
    /// insert: the attempt's end is the mark each of the join's steps reads, and the join is
    /// voided there (#1097, I1). After its insert it finishes, and the forwarded disconnect
    /// then leaves the entry, as on a client disconnect at that point. Then the error goes out, stamped
    /// with the session's connection, and the close behind it.
    private func refuseHandshakeSession(_ sessionID: SessionID, errorData: Data?, kind: WebSocketFrameKind, close: SessionClose) async {
        refusedSessions.insert(sessionID)
        let generation = sessionToConnectionGeneration[sessionID]
        let clientID = sessionToClient[sessionID] ?? ClientID("")
        let bound = removeSession(sessionID)
        // Counted in flight in this segment, as `onDisconnect` does (`closeSessionsForShutdown`).
        await forwardDisconnect(bound, sessionID: sessionID, clientID: clientID, generation: generation)
        if let errorData {
            await transport.sendSessionFrames([SessionFrame(data: errorData, sessionID: sessionID, connectionGeneration: generation, kind: kind)])
        }
        // Behind the error, so the close can't overtake it.
        await transport.closeSessionAfterQueuedFrames(sessionID, generation: generation, with: close)
    }

    /// The refused pre-join frame over the budget: its error, then the 1008 close.
    private func refuseOverBudget(_ sessionID: SessionID, errorData: Data, kind: WebSocketFrameKind) async {
        logger.warning("Too many refused frames before join; closing the session", metadata: [
            "sessionID": .string(sessionID.rawValue),
            "budget": .string("\(maxRefusedHandshakeFrames ?? 0)")
        ])
        await refuseHandshakeSession(sessionID, errorData: errorData, kind: kind, close: .handshakeRefusedFrames)
    }

    /// A join error frame, JSON as in the handshake: the client hasn't had its JoinResponse.
    private func joinErrorData(requestID: String, code: ErrorCode, message: String) -> Data? {
        let payload = ErrorPayload(code: code, message: message, details: ["requestID": AnyCodable(requestID)])
        return try? TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.error(payload))
    }

    // MARK: - Message Forwarding

    /// A sync ack for the session's bound instance; dropped when it isn't bound to one, or the
    /// instance has ended.
    private func forwardSyncAck(_ seq: UInt64, sessionID: SessionID) async {
        guard let bound = sessionToBound[sessionID],
              let adapter = await liveAdapter(of: bound) else { return }
        await adapter.onSyncAck(seq, from: sessionID)
    }
    
    /// Forward a message to the bound TransportAdapter.
    private func forwardToTransportAdapter(
        message: Data,
        sessionID: SessionID,
        transportMsg: TransportMessage,
        frame: RefusedFrame
    ) async {
        guard let bound = sessionToBound[sessionID] else {
            logger.warning("Message from session not bound to any land: \(sessionID.rawValue)")
            await sendError(
                to: sessionID,
                refusing: frame,
                code: .joinSessionNotConnected,
                message: "Not joined to any land. Send a join request first."
            )
            return
        }
        
        guard let adapter = await liveAdapter(of: bound) else {
            await holds.at(.boundInstanceEnded)
            logger.error("Land instance ended for bound session: landID=\(bound.landID.rawValue), epoch=\(bound.epoch)")
            // The stale binding goes, so the session can join again (`joinAlreadyJoined`). Only
            // if it is still this binding: during the awaits, the session may have left and
            // joined again. The epoch is the ticket.
            if sessionToBound[sessionID]?.epoch == bound.epoch {
                sessionToBound.removeValue(forKey: sessionID)
            }
            // The land ended under the session: the server's doing, not counted.
            await sendError(
                to: sessionID,
                refusing: nil,
                code: .joinRoomNotFound,
                message: "Land no longer exists"
            )
            return
        }

        // Forward message to TransportAdapter (already checked for a sync ack above).
        await adapter.onRoutedMessage(message, from: sessionID)
    }
    
    // MARK: - Response Helpers
    
    /// Send a join response to the client.
    private func sendJoinResponse(
        requestID: String,
        sessionID: SessionID,
        success: Bool,
        landType: String? = nil,
        landInstanceId: String? = nil,
        landID: String? = nil,
        playerID: String? = nil,
        playerSlot: Int32? = nil,
        encoding: String? = nil,
        reason: String? = nil,
        stateUpdateFeatures: [String]? = nil,
        via adapter: TransportAdapter? = nil
    ) async {
        do {
            let response = TransportMessage.joinResponse(
                requestID: requestID,
                success: success,
                landType: landType,
                landInstanceId: landInstanceId,
                landID: landID,
                playerID: playerID,
                playerSlot: playerSlot,
                encoding: encoding,
                reason: reason,
                stateUpdateFeatures: stateUpdateFeatures
            )
            
            // Use JSON encoder for handshake phase, configured encoder after joined
            let handshakePhase = sessionHandshakePhase[sessionID] ?? .awaitingJoin
            let encoder: any TransportMessageEncoder
            if handshakePhase.decodesAsHandshake {
                encoder = TransportEncodingConfig.json.makeMessageEncoder()
            } else {
                encoder = messageEncoder
            }
            
            let responseData = try encoder.encode(response)
            let kind = encoder.encoding.frameKind
            if let adapter {
                // Joined: same FIFO as the land's state frames, so it precedes firstSync (#60).
                await adapter.enqueueOutbound(responseData, to: sessionID, kind: kind)
            } else {
                await transport.sendSessionFrames([
                    SessionFrame(data: responseData, sessionID: sessionID, connectionGeneration: nil, kind: kind)
                ])
            }
        } catch {
            logger.error("Failed to send join response", metadata: [
                "requestID": .string(requestID),
                "sessionID": .string(sessionID.rawValue),
                "error": .string("\(error)")
            ])
        }
    }
    
    /// Send a join error to the client.
    /// - Parameters:
    ///   - frame: The client frame this refuses (`RefusedFrame`), or `nil` for an error that is
    ///     the server's doing: only a refused client frame counts against the session's pre-join
    ///     budget.
    ///   - generation: The connection the error is for, read in the segment that decided it;
    ///     `nil` for the session's current connection. See `deliver`.
    private func sendJoinError(
        requestID: String,
        sessionID: SessionID,
        refusing frame: RefusedFrame?,
        code: ErrorCode,
        message: String,
        details: [String: AnyCodable]? = nil,
        generation: UInt64? = nil
    ) async {
        do {
            var errorDetails = details ?? [:]
            errorDetails["requestID"] = AnyCodable(requestID)
            
            let errorPayload = ErrorPayload(code: code, message: message, details: errorDetails)
            let errorResponse = TransportMessage.error(errorPayload)
            
            // Use JSON encoder for handshake phase, configured encoder after joined
            let handshakePhase = sessionHandshakePhase[sessionID] ?? .awaitingJoin
            let encoder: any TransportMessageEncoder
            if handshakePhase.decodesAsHandshake {
                encoder = TransportEncodingConfig.json.makeMessageEncoder()
            } else {
                encoder = messageEncoder
            }
            
            let errorData = try encoder.encode(errorResponse)
            // A refused frame before the join is admitted counts against the session's budget,
            // in this segment: over it, this error is the last frame, then the 1008 close.
            if let frame, handshakePhase.decodesAsHandshake, countRefusedHandshakeFrame(sessionID, frame: frame) {
                await refuseOverBudget(sessionID, errorData: errorData, kind: encoder.encoding.frameKind)
                return
            }
            await deliver(errorData, kind: encoder.encoding.frameKind, to: sessionID, generation: generation)
        } catch {
            logger.error("Failed to send join error", metadata: [
                "requestID": .string(requestID),
                "sessionID": .string(sessionID.rawValue),
                "error": .string("\(error)")
            ])
        }
    }
    
    /// Send a generic error to the client.
    /// - Parameter frame: As for `sendJoinError`.
    private func sendError(
        to sessionID: SessionID,
        refusing frame: RefusedFrame?,
        code: ErrorCode,
        message: String,
        details: [String: AnyCodable]? = nil
    ) async {
        do {
            let errorPayload = ErrorPayload(code: code, message: message, details: details)
            let errorResponse = TransportMessage.error(errorPayload)
            
            // Use JSON encoder for handshake phase, configured encoder after joined
            let handshakePhase = sessionHandshakePhase[sessionID] ?? .awaitingJoin
            let encoder: any TransportMessageEncoder
            if handshakePhase.decodesAsHandshake {
                encoder = TransportEncodingConfig.json.makeMessageEncoder()
            } else {
                encoder = messageEncoder
            }
            
            let errorData = try encoder.encode(errorResponse)
            // A refused frame before the join is admitted counts against the session's budget,
            // in this segment: over it, this error is the last frame, then the 1008 close.
            if let frame, handshakePhase.decodesAsHandshake, countRefusedHandshakeFrame(sessionID, frame: frame) {
                await refuseOverBudget(sessionID, errorData: errorData, kind: encoder.encoding.frameKind)
                return
            }
            await deliver(errorData, kind: encoder.encoding.frameKind, to: sessionID)
        } catch {
            logger.error("Failed to send error", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "error": .string("\(error)")
            ])
        }
    }
    
    /// Sends a router frame. For a session that joined a land, the frame goes through that
    /// land's `TransportAdapter` writer, in order with the land's own frames (#60); during the
    /// handshake it goes to the transport directly.
    /// - Parameter generation: The connection the frame is for. In the handshake branch, the
    ///   transport drops the frame when a later connection took the ID (#941); `nil` sends to
    ///   whichever connection holds it.
    private func deliver(_ data: Data, kind: WebSocketFrameKind, to sessionID: SessionID, generation: UInt64? = nil) async {
        if case .joining(let attempt) = sessionHandshakePhase[sessionID], let pending = attempt.admitted {
            // In order with the land's own frames, through the writer the flip sends through.
            // Before the flip that puts it ahead of the JoinResponse, encoded with the land's
            // encoder while the client still expects JSON (MessagePack on a MessagePack land).
            // Only a misbehaving client gets a router frame then: a second join
            // (`joinAlreadyJoined`) or an undecodable frame.
            await pending.adapter.enqueueOutbound(data, to: sessionID, kind: kind)
        } else if case .joined = sessionHandshakePhase[sessionID],
           let bound = sessionToBound[sessionID],
           let adapter = await liveAdapter(of: bound) {
            await adapter.enqueueOutbound(data, to: sessionID, kind: kind)
        } else {
            await transport.sendSessionFrames([
                SessionFrame(data: data, sessionID: sessionID, connectionGeneration: generation, kind: kind)
            ])
        }
    }

    // MARK: - Query Methods
    
    /// Check if a session is connected.
    public func isConnected(sessionID: SessionID) -> Bool {
        sessionToClient[sessionID] != nil
    }
    
    /// Check if a session is bound to a land.
    public func isBound(sessionID: SessionID) -> Bool {
        sessionToBound[sessionID] != nil
    }
    
    /// Get the bound landID for a session.
    public func getBoundLandID(for sessionID: SessionID) -> LandID? {
        sessionToBound[sessionID]?.landID
    }
    
    /// The sessions bound to any instance with `landID`: after the ID is detached and stored
    /// again, both the detached instance's sessions and the new one's.
    public func getSessions(for landID: LandID) -> [SessionID] {
        // By session ID (#1580), not the map's per-process order.
        sessionToBound.filter { $0.value.landID == landID }.keys.sorted { $0.rawValue < $1.rawValue }
    }
}

/// Points where a test can hold the router (`LandRouter.installHolds`).
enum LandRouterHoldPoint: Hashable, Sendable {
    /// A connect after its state is written, before it reads the connection's generation from
    /// the transport (#1215).
    case connectGenerationRead
    /// A flip wait after its join flipped (the JoinResponse is sent), before the phase becomes
    /// `.joined` (#69).
    case flipWaitResumed
    /// A flip's answer as it starts, before the router drops the adapter's waiter
    /// (`forgetFlipWaiter`, #1451): the window before the router's first hop back.
    case flipEnded
    /// A flip's `.landClosed` refusal after it took the owed answer, before it sends to the
    /// connection it read (#546 B3-3d): a retry on the same connection can be admitted here.
    case landClosedTaken
    /// A flip wait whose join failed, after it read the connection generation and ended the
    /// attempt, before it sends the failure (#911): another join of the player can supersede
    /// the session, and its client reconnect under the ID, before the final frame goes out.
    case flipFailed
    /// A flip wait whose join failed, after its failure was sent and its adapter cleanup
    /// returned (#911): the event that the failure path of that session is done.
    case flipFailureHandled
    /// The join budget's timer fired, before it checks the attempt (#104).
    case joinBudgetExpired
    /// The join budget's timer after the adapter answered whether the admission started, before
    /// it re-checks the attempt (#860): the join's handler can leave its answer to the timer
    /// meanwhile (`leaveAnswerToExpiry`).
    case joinBudgetAdmissionAnswered
    /// The join budget's timer after it left the attempt to the join's handler (`expiring` is
    /// cleared, nothing was left to answer), as its last step (#860): from here only the
    /// handler answers.
    case joinBudgetLeftToHandler
    /// The join budget's timer right after it counted the admission's timeout of a start it
    /// ended, as its last step (#1295): the event a test waits on for the count. Not on the
    /// cancelled join's answer (`answerJoinBudgetTimeout`), whose send follows the count.
    case joinBudgetTimeoutCounted
    /// A join's handler that got a refused admission (nil) while the budget's timer waited for
    /// the adapter's answer, after it left its answer to that timer (#1295), as its last step.
    case admissionLeftToExpiry
    /// A join after its land was looked up or created, before the attempt binds the session
    /// (#97).
    case afterLand
    /// A join after its binding, right before `admitJoin` is called (#97).
    case beforeAdmit
    /// A join after `admitJoin` returned (or threw), before the attempt is checked (#97).
    case afterAdmit
    /// An off-path join right before it sends its JoinResponse (#97).
    case sendingJoinResponse
    /// An off-path join after its JoinResponse was sent, before `.joined` (#97).
    case joinResponseSent
    /// An off-path join right before it starts the session's initial sync (#97).
    case sendingInitialSync
    /// A disconnect's forward, in its Task, before it reaches the adapter (#1159).
    case disconnectForwarding
    /// A disconnect after the adapter handled the router's forward of it (#97).
    case disconnectForwarded
    /// A shutdown's sessions step found forwarded disconnects in flight, before it waits for
    /// them (#351).
    case waitingForDisconnectForwards
    /// A disconnect on arrival at the router, before it reads or changes the session's state.
    case disconnectEntry
    /// A forward found its session's bound instance ended, before it clears the binding (#390).
    case boundInstanceEnded
    /// A land stop's sessions step after its snapshot (the epoch marked closing, its sessions
    /// removed), before their leaves (#102).
    case stopSnapshot
    /// One session's leave in a land stop, before its adapter's `onDisconnect`: the leaves run
    /// concurrently, so a test orders them here, before they enter the membership queue (#555).
    case stopLeave(SessionID)
}

extension JoinFlipError {
    /// Whether the failure ends with the session's connection closed by the server: the
    /// router's final error frame and its close, the supersede's 4017 or the retire's 4018. A disconnected
    /// session is gone already, and a land that closed leaves the connection open for a retry.
    fileprivate var closesSession: Bool {
        switch self {
        case .superseded, .removedByHost, .timeout, .onJoinFailed, .eventOverflow, .inboundOverflow, .notAttached: true
        case .disconnected, .landClosed: false
        }
    }
}
