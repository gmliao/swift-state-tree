import Foundation
import SwiftStateTree
import SwiftStateTurns

/// A snapshot of a session's connection. `.unknown` means this transport keeps no connection ledger.
@PlainData
public enum LiveConnection: Sendable, Equatable {
    case unknown
    case none
    case live(UInt64)
}

// MARK: - Authenticated Info

/// Authenticated information extracted from JWT or other auth mechanisms
public struct AuthenticatedInfo: Sendable {
    public let playerID: String
    public let deviceID: String?
    public let metadata: [String: String]
    
    public init(playerID: String, deviceID: String? = nil, metadata: [String: String] = [:]) {
        self.playerID = playerID
        self.deviceID = deviceID
        self.metadata = metadata
    }
}

// MARK: - Transport Protocol

/// Protocol defining the interface for a network transport layer.
///
/// A Transport is responsible for:
/// 1. Managing connections (clients).
/// 2. Receiving messages from clients and forwarding them to the delegate (LandKeeper).
/// 3. Sending messages from the delegate to clients.
public protocol Transport: Actor {
    /// The delegate that handles incoming messages (typically an adapter for LandKeeper).
    var delegate: TransportDelegate? { get set }
    
    /// Starts the transport (e.g., starts listening on a port).
    func start() async throws
    
    /// Stops the transport.
    func stop() async throws
    
    /// Enqueues a message for delivery. Returns immediately; delivery is asynchronous.
    ///
    /// - Parameters:
    ///   - message: The message payload (already encoded as Data or TransportMessage).
    ///   - target: The recipients of the message.
    func send(_ message: Data, to target: EventTarget)

    /// Enqueues multiple messages in a single actor call. Reduces actor contention when sending many updates.
    /// Default implementation falls back to individual sends. Override for batch optimization (e.g. WebSocketTransport).
    ///
    /// - Parameter updates: Pairs of (message, target) to send.
    func sendBatch(_ updates: [(Data, EventTarget)]) async

    /// Sends frames that each address one session, in array order. This is the only call a
    /// `TransportAdapter` makes to send (through its `OutboundWriter`).
    ///
    /// A transport that tracks connection generations drops a frame whose
    /// `connectionGeneration` differs from the session's current connection. The default
    /// implementation ignores generations and forwards to `sendBatch` with `.session` targets.
    func sendSessionFrames(_ frames: [SessionFrame]) async

    /// Closes one session's connection from the server side. `TransportAdapter` calls it when it
    /// had to drop a frame for the session (outbound writer ceiling): the client reconnects and
    /// rejoins with a fresh firstSync instead of staying on state it can no longer patch.
    ///
    /// The default does nothing; the adapter still stops sending to the session.
    func closeSession(_ sessionID: SessionID) async

    /// Closes one session's connection from the server side with an application close code and
    /// reason (`SessionClose`), for a client that acts on the code (the sync-lag closes, #332).
    /// The default ignores the code and calls `closeSession(_:)`.
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async

    /// `closeSession(_:with:)` only while the session's connection is still the one with
    /// `generation` (nil: any). A close decided about one connection never closes the next one
    /// that reuses the session ID. The default ignores the generation.
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async

    /// Whether `closeSession` actually closes the connection. `false` (the default) means a
    /// session the adapter ends stays connected but gets no more frames until it reconnects.
    nonisolated var supportsCloseSession: Bool { get }

    /// Closes the session after the frames already queued for it have been handed to its
    /// connection (bounded by `JoinFlipConfig.finalFrameCloseTimeout`), so a closing error
    /// frame isn't overtaken by the close. The default closes at once (`closeSession`), which
    /// may drop frames still queued.
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID) async

    /// `closeSessionAfterQueuedFrames(_:)` only while the session's connection is the one with
    /// `generation` (nil: any), so a close decided about one connection never closes the next one
    /// that reuses the session ID. The default ignores the generation.
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?) async

    /// `closeSessionAfterQueuedFrames(_:generation:)`, closing with `close` instead of a plain
    /// 1000: a superseded session's 4017 goes out behind the frames queued for it (#909). A
    /// connection gets one close: when an ordered close is already pending for it, this one is
    /// ignored, and the first one's code goes out (#911).
    ///
    /// The default keeps the ordered close a transport already has for a plain close: with
    /// `.normal` it calls `closeSessionAfterQueuedFrames(_:generation:)`. Any other code needs
    /// the transport to implement this method; the default closes at once with the code
    /// (`closeSession(_:with:generation:)`), which may drop frames still queued.
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose) async

    /// Whether the connection of `generation` is still `sessionID`'s live one, read without
    /// awaiting the transport (#1272, #546 B3-4): `true` live, `false` ended (or replaced), `nil`
    /// not known. A bind reads it in its own synchronous segment, before its first binding write,
    /// and refuses only on `false`. The read races the transport's own removal of a connection;
    /// a removal after the read reaches the adapter as a disconnect, after the bind.
    ///
    /// The default answers `nil`: a transport that keeps no such ledger binds as before.
    nonisolated func isLiveConnection(_ sessionID: SessionID, generation: UInt64) -> Bool?

    /// The live generation for a direct join. `.unknown` means this transport keeps no connection ledger.
    nonisolated func liveConnection(of sessionID: SessionID) -> LiveConnection
}

extension Transport {
    /// Default: send each update individually.
    public func sendBatch(_ updates: [(Data, EventTarget)]) async {
        for (data, target) in updates {
            send(data, to: target)
        }
    }

    /// Default: cannot close sessions.
    public func closeSession(_ sessionID: SessionID) async {}

    /// Default: the generation is ignored; `closeSession(_:with:)`.
    public func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        await closeSession(sessionID, with: close)
    }

    /// Default: the code and reason are dropped; `closeSession(_:)`.
    public func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        await closeSession(sessionID)
    }

    /// Default: `closeSession` is a no-op.
    public nonisolated var supportsCloseSession: Bool { false }

    /// Default: the generation is ignored; `closeSessionAfterQueuedFrames(_:)`.
    public func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?) async {
        await closeSessionAfterQueuedFrames(sessionID)
    }

    /// Default: close at once.
    public func closeSessionAfterQueuedFrames(_ sessionID: SessionID) async {
        await closeSession(sessionID)
    }

    /// Default: a plain close takes the transport's ordered close
    /// (`closeSessionAfterQueuedFrames(_:generation:)`); any other code closes at once with it.
    public func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose) async {
        if close == .normal {
            await closeSessionAfterQueuedFrames(sessionID, generation: generation)
        } else {
            await closeSession(sessionID, with: close, generation: generation)
        }
    }

    public nonisolated func liveConnection(of sessionID: SessionID) -> LiveConnection { .unknown }

    /// Default: not known.
    public nonisolated func isLiveConnection(_ sessionID: SessionID, generation: UInt64) -> Bool? { nil }

    /// Default: no generation check; forwards to `sendBatch`.
    public func sendSessionFrames(_ frames: [SessionFrame]) async {
        await sendBatch(frames.map { ($0.data, .session($0.sessionID)) })
    }
}

// MARK: - Transport Delegate

/// Delegate protocol for handling events from the Transport layer.
extension Transport {
    /// Clears the delegate if it is `delegate` itself, for a destroyed land's adapter dropping
    /// its own link (#346); a newer delegate (the router of a shared transport) stays. On the
    /// protocol, so every transport, not only `WebSocketTransport`, is released.
    func releaseDelegate(ifIdenticalTo delegate: AnyObject) {
        if let current = self.delegate, current as AnyObject === delegate {
            self.delegate = nil
        }
    }
}

public protocol TransportDelegate: Sendable {
    /// Called when a client connects. `sessionID` is never reused across connections: a host or transport passes a fresh ID for every connection, also after the old one is fully gone (the contract, #652).
    /// - Parameters:
    ///   - sessionID: The session identifier
    ///   - clientID: The client identifier
    ///   - authInfo: Optional authenticated information (e.g., from JWT validation)
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async
    
    /// Called when a client disconnects.
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async
    
    /// Called when a message is received from a client.
    ///
    /// **Precondition: serial delivery per session.** A transport delivers one session's
    /// messages one at a time, each after the previous call returned (the NIO server's inbound
    /// chain does). `LandRouter` and `TransportAdapter` rely on it: no frame of a session reaches
    /// them while its join is between its binding and its admission, so the frames a client sends
    /// during its join are deferred in order (#69).
    func onMessage(_ message: Data, from sessionID: SessionID) async
}

/// A delegate that also learns each message's frame kind, from a transport that knows it
/// (`WebSocketTransport.handleIncomingMessage(sessionID:data:kind:)`). The transport calls this
/// form instead of `onMessage(_:from:)`; serial delivery per session holds as there.
public protocol FrameKindTransportDelegate: TransportDelegate {
    func onMessage(_ message: Data, kind: WebSocketFrameKind, from sessionID: SessionID) async
}

// MARK: - Transport Send Queue

/// Thread-safe queue for non-blocking send. When available, producers enqueue without awaiting the transport actor.
///
/// No longer used: `TransportAdapter` sends through its own ordered `OutboundWriter` (#60), and
/// `WebSocketTransport.transportSendQueue` returns `nil`. Kept for source compatibility.
public protocol TransportSendQueue: Sendable {
    func enqueue(_ message: Data, to target: EventTarget)
    func enqueueBatch(_ updates: [(Data, EventTarget)])
}

// MARK: - Event Target

/// Specifies the recipients of a message.
public enum EventTarget: Sendable {
    /// Send to a specific session/connection.
    case session(SessionID)
    
    /// Send to a specific player (could be multiple sessions).
    ///
    /// A transport routes it through its own player map, where a session is mapped once its
    /// join commits the mapping. A joiner flips (gets its JoinResponse, seed and first sync) in
    /// its commit tick, before that commit (#546 B3-3d 1c-2b, #1328), so a transport-level
    /// player send reaches it only after the commit. The adapter's own frames don't wait: it
    /// expands a player target through its membership and sends to sessions.
    case player(PlayerID)
    
    /// Broadcast to all connected clients.
    case broadcast
    
    /// Broadcast to all except a specific session (e.g., "everyone else").
    case broadcastExcept(SessionID)
}

/// A server-side close's WebSocket status code and reason (RFC 6455 § 7.4).
public struct SessionClose: Sendable, Equatable {
    /// The largest reason, in UTF-8 bytes: a close frame's payload is at most 125 bytes, two of
    /// them the code.
    public static let maxReasonBytes = 123

    public let code: UInt16
    /// The reason, cut at a character boundary to `maxReasonBytes`.
    public let reason: String
    /// How long the server keeps the connection open after its close frame is written (#339).
    /// Meanwhile it reads and discards what the client sends, until the client's close frame
    /// arrives or the grace ends, then closes the channel. Closing at once with unread inbound
    /// data makes the kernel send an RST, which can discard the close frame on the client's side
    /// (the client then sees 1006 instead of this code). `nil` or zero closes the channel as soon
    /// as the frame is written.
    public let closeGrace: Duration?

    public init(code: UInt16, reason: String = "", closeGrace: Duration? = nil) {
        self.code = code
        self.reason = SessionClose.truncated(reason)
        self.closeGrace = closeGrace
    }

    /// 1000, no reason: what `closeSession(_:)` sends.
    public static let normal = SessionClose(code: 1000)

    /// 1001 Going Away: the server is shutting down (#351). It carries a short close grace
    /// (decision C2a), so a client still sending gets the close frame instead of an RST. The
    /// grace runs inside the shutdown's close-sessions step: the closes are issued concurrently,
    /// and the step ends by its deadline whether or not every grace has finished.
    package static let goingAway = SessionClose(code: 1001, reason: "server shutting down", closeGrace: .milliseconds(500))

    /// 1009 Message Too Big: a frame before the join was admitted was over
    /// `HandshakeFrameLimit`. The same short close grace as `goingAway`, since the client may
    /// still be sending.
    package static let handshakeFrameTooBig = SessionClose(code: 1009, reason: "frame before join too big", closeGrace: .milliseconds(500))

    /// 1008 Policy Violation: the session's pre-join frames were refused more often than
    /// `HandshakeFrameLimit`'s budget allows. The same short close grace.
    package static let handshakeRefusedFrames = SessionClose(code: 1008, reason: "too many refused frames before join", closeGrace: .milliseconds(500))

    /// 4014: the session's land was stopped (#102). The same short close grace as `goingAway`.
    package static let landStopped = SessionClose(code: Code.landStopped, reason: "land stopped", closeGrace: .milliseconds(500))

    /// 4016: the session's land failed (#535). The same short close grace as `landStopped`.
    package static let landFailed = SessionClose(code: Code.landFailed, reason: "land failed", closeGrace: .milliseconds(500))

    /// 4017: the session was replaced by a newer join of the same player (#861; one session per
    /// player, newest wins). The same short close grace as `landStopped`.
    package static let superseded = SessionClose(code: Code.superseded, reason: "logged in elsewhere", closeGrace: .milliseconds(500))

    /// 4018: the host removed the session's player from the keeper behind the adapter (#1069).
    /// The same short close grace as `superseded`.
    package static let removedByHost = SessionClose(code: Code.removedByHost, reason: "removed by the host", closeGrace: .milliseconds(500))

    /// Application close codes (4000–4999). 4008 is `SendBacklogBound`'s, written by the NIO
    /// handler itself; the sync-lag codes (#332) are sent through `closeSession(_:with:)`.
    public enum Code {
        public static let sendBacklog: UInt16 = 4008
        // 4009 is unassigned: a sync-lag resync happens in place, without a close.
        /// The client kept falling behind, or couldn't take its own full view; it doesn't rejoin
        /// on its own.
        public static let slowConsumer: UInt16 = 4010
        /// The client stopped acking syncs; it doesn't rejoin on its own.
        public static let unresponsive: UInt16 = 4011
        /// Reserved, no longer sent (#535): a full view that doesn't encode ends the land, which
        /// closes its sessions with `landFailed` (4016). Until #535 it closed a session whose
        /// resync snapshot or first view kept failing to encode (#357). A server code must not
        /// reuse it.
        public static let unencodableView: UInt16 = 4012
        // 4013 is reserved: the TypeScript SDK sends it (`invalidRowEntry`) when a row entry
        // breaks the strict rules. A server code must not reuse it.
        /// The land the session was in was stopped (the admin API's `DELETE /admin/lands/:landID`,
        /// `LandServerProtocol.stopLand`, #102). Unlike 1001, it says this land is gone, not the
        /// server: a client doesn't retry it. A join for the same land ID gets a new instance.
        public static let landStopped: UInt16 = 4014
        // 4015 is unassigned: no sync failure is confined to one session (#535).
        /// The land the session was in failed: a sync value or frame didn't convert or encode,
        /// or a handler threw after writing synced state (#535), and the land was ended. A
        /// client doesn't retry it; a join for the same land ID gets a new instance.
        public static let landFailed: UInt16 = 4016
        /// A newer join of the same player replaced this session (#861; one session per player,
        /// newest wins). Only this connection closes: the player and the land live on in the
        /// newer session. A client doesn't reconnect on it, or two clients of one player would
        /// replace each other in a loop.
        public static let superseded: UInt16 = 4017
        /// The host removed the session's player from the land (a keeper leave the session
        /// didn't ask for, #1069). Only this connection closes. A client doesn't rejoin on its
        /// own: the host decides whether the player comes back. Only removals the adapter is
        /// told of close a session: a removal notice lost to a full mailbox closes nothing.
        public static let removedByHost: UInt16 = 4018
    }

    private static func truncated(_ reason: String) -> String {
        guard reason.utf8.count > maxReasonBytes else { return reason }
        var out = ""
        var bytes = 0
        for character in reason {
            let size = String(character).utf8.count
            if bytes + size > maxReasonBytes { break }
            out.append(character)
            bytes += size
        }
        return out
    }
}

