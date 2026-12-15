// Sources/SwiftStateTreeNIO/WebSocketSessionHandler.swift
//
// ChannelHandler for WebSocket sessions.

import Foundation
import Logging
import NIOCore
import NIOWebSocket
import SwiftStateTree
import SwiftStateTreeTransport

/// ChannelHandler that manages a single WebSocket session.
///
/// This handler:
/// - Processes incoming WebSocket frames
/// - Handles ping/pong automatically with keepalive
/// - Bridges to WebSocketTransport for message routing
/// - Uses batched message processing to reduce Task overhead
/// - Stops reading the channel while too much it read is not yet delivered (#113)
final class WebSocketSessionHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    let sessionID: SessionID
    let path: String
    let transport: WebSocketTransport
    let authInfo: AuthenticatedInfo?
    let logger: Logger

    /// The channel's event loop. Every `var` below is read and written only on it: `send` and
    /// `close`, called from any thread, hop here before they look at `context` or `isClosed`
    /// (#144).
    private let eventLoop: any EventLoop
    /// Set in `handlerAdded`, cleared in `handlerRemoved`: a write never goes through the
    /// context of a removed handler.
    private var context: ChannelHandlerContext?
    private var connection: NIOWebSocketConnection?
    /// The close handshake started (this side's or the peer's close frame), or the handler was
    /// removed: no more writes. The channel may still be open, waiting for the close frame to be
    /// written, which a stalled client never lets happen.
    private var isClosed: Bool = false
    /// `context.close` was called: the channel itself is closing. The send backlog bound still
    /// acts while only `isClosed` is set (#61).
    private var channelCloseRequested = false
    /// How many times `context.close` was called on this channel (tests: it is called once).
    private(set) var channelCloseCallsForTesting = 0

    /// Closes the channel: every close of it goes through here.
    private func closeChannel(_ context: ChannelHandlerContext) {
        channelCloseRequested = true
        channelCloseCallsForTesting += 1
        context.close(promise: nil)
    }

    /// Pending messages to be processed in batch
    private var pendingMessages: [(data: Data, kind: WebSocketFrameKind)] = []
    /// Whether a flush task is scheduled
    private var flushScheduled: Bool = false
    /// Maximum messages per batch before immediate flush
    private static let maxBatchSize = 64

    /// Connect, message batches and disconnect reach the transport in this order (a join sent
    /// right after the upgrade must not overtake the connection's registration).
    private let inbound = InboundTaskChain()
    /// The disconnect went into `inbound` (exactly once, whoever started the close).
    private var disconnectEnqueued = false
    /// Set by the connect closure when the transport rejects this connection (its `SessionID`
    /// is still held). Read only by closures on `inbound`, never by the event loop: the chain
    /// runs them one after another, so the connect closure's write is seen by every later one.
    private let rejection = InboundChainFlag()

    /// Waits until every inbound operation enqueued so far has run (tests).
    func waitForInboundIdle() async {
        await inbound.waitForIdle()
    }

    #if DEBUG
    /// Debug only: inbound operations (connect, message batches, disconnect) handed to the chain
    /// and not yet finished (tests): while the connect is held, the others are queued behind it.
    var inboundChainUnfinishedForTesting: Int { inbound.unfinishedCount }
    #endif

    // MARK: - Inbound backlog (#113)

    /// When this session stops being read.
    let inboundBacklogBound: InboundBacklogBound
    /// Messages (and bytes) read and not yet delivered to the transport: pending a flush, or
    /// queued on `inbound`; and whether reading is stopped at the bound. The loop adds, the
    /// chain subtracts each batch once its last message is delivered.
    private let inboundBacklogCount: InboundBacklogCounter
    /// A `read()` was withheld while paused; forwarded when reading resumes. Event loop only.
    private var inboundReadPending = false
    /// When the current pause began. Event loop only.
    private var inboundPausedSince: NIODeadline?
    /// This session's inbound backlog, measured. Read and written on the event loop only.
    private(set) var inboundBacklog = InboundBacklogStats()
    /// Whether reading is stopped at the bound (tests).
    var isInboundReadPausedForTesting: Bool { inboundBacklogCount.isPaused }
    /// Messages read and not yet delivered (tests).
    var inboundQueuedMessagesForTesting: Int { inboundBacklogCount.queuedMessages }

    /// What `inboundBacklogEventForTesting` reports.
    enum InboundBacklogTestEvent: Sendable {
        /// A batch left the backlog (delivered or dropped), and the resume hop it needs, if any,
        /// is queued: a loop task submitted after this runs after that hop. A stopped
        /// `StopFence` drops the hop instead (a server stopping), so it never runs. On the chain,
        /// any thread.
        case delivered
        /// The resume hop a drain queued has run, whether or not it resumed. On the event loop.
        case resumeHopRan
    }

    /// Called after each change to the backlog that has nothing observable to follow it, so a
    /// test waits on it instead of polling the counts (#458). `nil` outside tests: then it costs
    /// one nil check.
    private let inboundBacklogEventForTesting: (@Sendable (InboundBacklogTestEvent) -> Void)?

    /// Fragment reassembly: buffer for accumulating fragmented message payloads
    private var fragmentBuffer: WebSocketFragmentReassembler.PartialMessage?

    // MARK: - Ping/Pong Keepalive
    
    /// Time between pings.
    static let pingInterval: TimeAmount = .seconds(30)
    /// The pong timeout without configuration (`NIOWebSocketServerConfiguration.pongTimeout`).
    static let defaultPongTimeout: TimeAmount = .seconds(20)
    /// A ping followed by no inbound frame within this closes the connection with 1001 (#108).
    /// Any frame read from the peer counts as liveness, not only the pong (as in MQTT keepalive),
    /// so a live client whose pong is late but which keeps sending actions stays open. The clock
    /// starts when the ping is written to the channel, not when it reaches the wire. Below
    /// `pingInterval`, so each ping's deadline fires before the next ping.
    let pongTimeout: TimeAmount
    /// How long a server close waits for its close frame to be written before it closes the
    /// channel anyway (#229). A client that stops reading while its channel is still writable
    /// never completes that write, and no unwritable episode arms the send backlog bound.
    static let defaultCloseFrameTimeout: TimeAmount = .seconds(5)
    let closeFrameTimeout: TimeAmount
    /// The forced close of a server close whose frame wasn't written in `closeFrameTimeout`;
    /// cancelled when the write completes, by another close of the channel, or on removal.
    private var closeFrameDeadline: Scheduled<Void>?
    var closeFrameDeadlineForTesting: Scheduled<Void>? { closeFrameDeadline }

    // MARK: - Close grace (#339)

    /// In a server close's grace: its close frame is written and the channel stays open, read
    /// past an inbound pause, with every frame discarded until the client's close frame or the
    /// grace's end. Closing at once with unread inbound data makes the kernel send an RST, which
    /// can discard the close frame on the client's side. Event loop only.
    private(set) var isInCloseGrace = false
    /// The client's close frame arrived while this side's close frame waited to be written: the
    /// channel closes when the write completes, without a grace.
    private var peerCloseReceived = false
    /// The end of the grace: closes the channel. Cancelled by the client's close frame, another
    /// close of the channel, or on removal.
    private var closeGraceDeadline: Scheduled<Void>?
    var closeGraceDeadlineForTesting: Scheduled<Void>? { closeGraceDeadline }
    /// Data frames read and discarded during a close grace (tests).
    private(set) var closeGraceDiscardedFramesForTesting = 0
    /// Set when a NIO frame-decoder error reaches `errorCaught`: the decoder can no longer deliver
    /// the peer's close frame, so no grace should start (or any running grace should end).
    private var decoderFailed = false
    /// Counts pong-timeout closes when transport profiling is on.
    private let profilerCounters: TransportProfilerCounters?
    /// The lifecycle log's `sessionClosed` line (off unless `LAND_LIFECYCLE_LOG_PATH` is set).
    private let lifecycleLog: LandLifecycleLog?
    /// Set by the first close decided for this session; later decisions don't overwrite it.
    private(set) var closeCause: SessionCloseCause?

    /// Whether `error` means the peer's connection went away (a reset, a broken pipe, a timed-out
    /// connection), rather than an error this side closes on. (An EOF isn't an error in NIO: it
    /// ends in `channelInactive`.)
    static func isConnectionLoss(_ error: Error) -> Bool {
        if let ioError = error as? IOError {
            return [ECONNRESET, EPIPE, ETIMEDOUT].contains(ioError.errnoCode)
        }
        return false
    }

    /// Maps NIO's frame-decoder errors to their RFC 6455 close codes. Exhaustive so a new NIO
    /// case breaks the build.
    ///
    /// - Note: Spell `NIOWebSocket.NIOWebSocketError`, not the bare name: this module declares
    ///   its own `NIOWebSocketError`, which shadows NIO's inside `SwiftStateTreeNIO`. A bare cast
    ///   compiles but never matches.
    static func closeCode(for error: NIOWebSocket.NIOWebSocketError) -> WebSocketErrorCode {
        switch error {
        case .invalidFrameLength: return .messageTooLarge
        case .fragmentedControlFrame: return .protocolError
        case .multiByteControlFrameLength: return .protocolError
        }
    }

    /// Records the close decided now, in the segment that decides it: the first one only.
    private func noteCloseCause(_ cause: SessionCloseCause, code: WebSocketErrorCode?) {
        guard closeCause == nil else { return }
        closeCause = cause
        lifecycleLog?.logSessionClosed(
            sessionID: sessionID,
            cause: cause,
            code: code.map { Int(UInt16(webSocketErrorCode: $0)) }
        )
    }
    /// Scheduled ping task
    private var pingTask: Scheduled<Void>?
    /// The close of an unanswered ping, `pongTimeout` after it; cancelled by the pong.
    private var pongDeadline: Scheduled<Void>?
    /// Whether we're waiting for a pong response
    private var waitingForPong: Bool = false
    /// Last pong received time
    private var lastPongTime: NIODeadline = .now()

    // MARK: - Send backlog (#61)

    /// This session's outbound backlog, measured (#61 step 1); `sendBacklogBound` bounds it.
    struct SendBacklogStats: Equatable, Sendable {
        /// The largest `bufferedWritableBytes` sampled while the channel was unwritable: bytes
        /// NIO's outbound buffer held, written but not yet accepted by the socket. Sampled only
        /// above the high watermark (when the channel turns unwritable, and after each write
        /// while it stays so), so the writable path costs one `isWritable` read; 0 means the
        /// channel never went above it.
        var maxBufferedBytes = 0
        /// Times the channel became unwritable (above its high watermark).
        var unwritableEpisodes = 0
        /// The longest finished unwritable episode.
        var longestUnwritable: TimeAmount = .zero
    }
    /// Read and written on the event loop only, like the other state here.
    private(set) var sendBacklog = SendBacklogStats()
    /// When the current unwritable episode began, or `nil` while writable.
    private var unwritableSince: NIODeadline?
    /// When this session's backlog closes it (#61 step 3).
    let sendBacklogBound: SendBacklogBound
    /// The close of an episode that outlasts `sendBacklogBound.maxUnwritable`; scheduled when the
    /// episode opens (also while a close handshake waits), cancelled when it ends (writable
    /// again, or the handler removed).
    private var unwritableDeadline: Scheduled<Void>?
    /// The bound that closed this session, if one did.
    private(set) var sendBacklogBreach: SendBacklogBreach?
    /// The unwritable timer, if scheduled (tests check that it is cancelled, not just guarded).
    var unwritableDeadlineForTesting: Scheduled<Void>? { unwritableDeadline }

    /// The server's stop fence (#351): every hand-off to the event loop from another thread goes
    /// through it, so none reaches the loop after the server shut its group down. `nil` (tests
    /// that build a handler alone) hands off directly.
    let stopFence: StopFence?

    /// Hands `work` to the event loop from another thread, through the stop fence. Dropped (and
    /// counted by the fence) once the server is shutting its event loops down.
    private func hop(_ work: @escaping @Sendable () -> Void) {
        let eventLoop = self.eventLoop
        guard let stopFence else {
            eventLoop.execute(work)
            return
        }
        stopFence.submit { eventLoop.execute(work) }
    }

    init(
        sessionID: SessionID,
        path: String,
        transport: WebSocketTransport,
        authInfo: AuthenticatedInfo? = nil,
        eventLoop: any EventLoop,
        pongTimeout: TimeAmount = WebSocketSessionHandler.defaultPongTimeout,
        profilerCounters: TransportProfilerCounters? = nil,
        sendBacklogBound: SendBacklogBound = .default,
        closeFrameTimeout: TimeAmount = WebSocketSessionHandler.defaultCloseFrameTimeout,
        inboundBacklogBound: InboundBacklogBound = .default,
        lifecycleLog: LandLifecycleLog? = LandLifecycleLog.shared,
        stopFence: StopFence? = nil,
        inboundBacklogEventForTesting: (@Sendable (InboundBacklogTestEvent) -> Void)? = nil,
        logger: Logger
    ) {
        self.inboundBacklogEventForTesting = inboundBacklogEventForTesting
        self.stopFence = stopFence
        self.lifecycleLog = lifecycleLog
        self.inboundBacklogBound = inboundBacklogBound
        self.inboundBacklogCount = InboundBacklogCounter(bound: inboundBacklogBound)
        precondition(closeFrameTimeout > .zero, "closeFrameTimeout must be positive")
        self.closeFrameTimeout = closeFrameTimeout
        precondition(
            pongTimeout > .zero && pongTimeout < Self.pingInterval,
            "pongTimeout must be positive and below the ping interval (\(Self.pingInterval))"
        )
        self.pongTimeout = pongTimeout
        self.profilerCounters = profilerCounters
        self.sendBacklogBound = sendBacklogBound
        self.eventLoop = eventLoop
        self.sessionID = sessionID
        self.path = path
        self.transport = transport
        self.authInfo = authInfo
        self.logger = logger
    }

    // MARK: - ChannelInboundHandler

    func handlerAdded(context: ChannelHandlerContext) {
        precondition(context.eventLoop === eventLoop, "WebSocketSessionHandler added to a channel on another event loop")
        self.context = context

        // The session's first lifecycle line, before the transport sees the connection. The
        // peer's address is read only when the log is on.
        if let lifecycleLog {
            let peer = context.channel.remoteAddress
            lifecycleLog.logSessionOpened(sessionID: sessionID, peerHost: peer?.ipAddress, peerPort: peer?.port)
        }

        // Create connection wrapper
        let connection = NIOWebSocketConnection(
            channel: context.channel,
            handler: self
        )
        self.connection = connection

        // Register with transport
        inbound.enqueue {
            let acceptance = await self.transport.handleConnection(
                sessionID: self.sessionID,
                connection: connection,
                authInfo: self.authInfo
            )
            guard acceptance == .accepted else {
                // The transport closed the connection. Its frames and its disconnect are keyed by
                // a SessionID another connection holds, so none of them may reach the transport.
                self.rejection.set()
                self.logger.warning("WebSocket session rejected", metadata: [
                    "sessionID": .string(self.sessionID.rawValue),
                    "path": .string(self.path),
                ])
                return
            }

            self.logger.info(
                "WebSocket session connected",
                metadata: [
                    "sessionID": .string(self.sessionID.rawValue),
                    "path": .string(self.path),
                ]
            )
        }
        
        // Start ping keepalive, at this session's own phase of the interval (#108).
        schedulePing(context: context, in: Self.initialPingDelay(for: sessionID))
    }

    func channelInactive(context: ChannelHandlerContext) {
        // Recorded here, not in `handlerRemoved` a tick later: in that gap a queued transport
        // close or a due pong deadline would otherwise take the first cause of a connection
        // that is already gone. A close decided before this keeps its cause.
        noteCloseCause(.connectionLost, code: nil)
        isClosed = true
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        // An episode still open ends with the session, so the profiler's gauge comes back down.
        // NIO runs this a tick after `channelInactive`, so that episode's length includes the
        // gap; it is small next to the profiler's 1 s windows.
        noteWritability(true, at: eventLoop.now)
        if inboundBacklogCount.endPause() { notePauseEnded(at: eventLoop.now) }
        unwritableDeadline?.cancel()  // also ended by the line above; kept explicit
        unwritableDeadline = nil
        closeFrameDeadline?.cancel()
        closeFrameDeadline = nil
        closeGraceDeadline?.cancel()
        closeGraceDeadline = nil
        // Cancel ping task
        pingTask?.cancel()
        pingTask = nil
        pongDeadline?.cancel()
        pongDeadline = nil
        self.context = nil
        // A fallback for a handler removed without `channelInactive` (removed from a live
        // pipeline): normally the cause is already recorded.
        noteCloseCause(.connectionLost, code: nil)

        // Also after a close this handler started (`close(code:)`, e.g. a pong timeout) or a
        // client close frame: the transport must learn the session ended in every case.
        isClosed = true
        enqueueDisconnect()
    }

    /// Hands the session's disconnect to the transport after every message read before it.
    private func enqueueDisconnect() {
        guard !disconnectEnqueued else { return }
        disconnectEnqueued = true
        // A batch smaller than `maxBatchSize` is flushed from a later event-loop task; a frame
        // read in the same turn as the close would otherwise be enqueued after the disconnect.
        flushPendingMessages()
        inbound.enqueue {
            // A rejected connection never had a session of its own to end.
            guard !self.rejection.isSet else { return }
            await self.transport.handleDisconnection(sessionID: self.sessionID)

            self.logger.info(
                "WebSocket session disconnected",
                metadata: [
                    "sessionID": .string(self.sessionID.rawValue),
                ]
            )
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if isInCloseGrace {
            handleFrameInCloseGrace(frame, context: context)
            return
        }
        // Once the connection is failed, discard all frames (RFC 6455 §7.1.7). A close frame
        // from the peer completes the handshake; anything else is dropped without processing.
        if isClosed {
            if frame.opcode == .connectionClose { peerCloseReceived = true }
            return
        }
        // Any frame from the peer shows it is alive: it answers an outstanding ping (#108).
        notePeerAlive()

        // A client MUST mask every frame (RFC 6455 §5.1); the server fails the connection with 1002.
        // A key of all zeros is still a key: the check is for its absence.
        if frame.maskKey == nil {
            failConnection(code: .protocolError)
            return
        }

        // RSV1–3 MUST be 0 unless a negotiated extension defines them (RFC 6455 §5.2).
        if frame.rsv1 || frame.rsv2 || frame.rsv3 {
            failConnection(code: .protocolError)
            return
        }

        switch frame.opcode {
        case .binary, .text, .continuation:
            handleDataFrame(frame, context: context)

        case .ping:
            handlePing(frame, context: context)

        case .pong:
            handlePong(frame, context: context)

        case .connectionClose:
            handleClose(frame, context: context)

        default:
            // Unknown or reserved opcode: Fail the connection (RFC 6455 §5.2).
            failConnection(code: .protocolError)
        }
    }

    /// Fails the connection for a peer's protocol error (RFC 6455 §7.1.7): drops the unfinished
    /// message, records the cause as `.error` with `code`, sends the close frame and hands the
    /// disconnect to the transport now, without waiting for the close frame's write.
    private func failConnection(code: WebSocketErrorCode) {
        fragmentBuffer = nil
        noteCloseCause(.error, code: code)
        closeOnLoop(code: code)
        enqueueDisconnect()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // After the frame decoder throws, ByteToMessageHandler wraps every later read in
        // ByteToMessageDecoderError.dataReceivedInErrorState. When a close is already in flight
        // (`isClosed`), let it finish: the write-completion or deadline (#229) closes the channel.
        // When a close grace is active, the failed decoder can never deliver the peer's close
        // frame, so end the grace immediately.
        if case .dataReceivedInErrorState = error as? ByteToMessageDecoderError {
            if isInCloseGrace {
                closeGraceDeadline?.cancel()
                closeGraceDeadline = nil
                guard !channelCloseRequested else { return }
                closeChannel(context)
            }
            return
        }

        logger.error(
            "WebSocket error",
            metadata: [
                "sessionID": .string(sessionID.rawValue),
                "error": .string(String(describing: error)),
            ]
        )

        if let decoderError = error as? NIOWebSocket.NIOWebSocketError {
            decoderFailed = true
            if isInCloseGrace {
                closeGraceDeadline?.cancel()
                closeGraceDeadline = nil
                guard !channelCloseRequested else { return }
                closeChannel(context)
                return
            }
            failConnection(code: Self.closeCode(for: decoderError))
            return
        }

        noteCloseCause(Self.isConnectionLoss(error) ? .connectionLost : .error, code: nil)

        // Close on error, through `closeChannel` like every close: a close already requested
        // (a server close whose frame is pending, say) isn't requested a second time.
        guard !channelCloseRequested else { return }
        closeChannel(context)
    }

    // MARK: - Frame Handlers

    private func handleDataFrame(_ frame: WebSocketFrame, context: ChannelHandlerContext) {
        let result = WebSocketFragmentReassembler.process(frame: frame, fragmentBuffer: &fragmentBuffer)

        switch result {
        case .complete(let data, let kind):
            enqueueMessage(data, kind: kind, context: context)

        case .incomplete:
            break

        case .ignored:
            logger.warning(
                "WebSocket frame ignored",
                metadata: [
                    "opcode": .string(String(describing: frame.opcode)),
                    "sessionID": .string(sessionID.rawValue),
                ]
            )

        case .badFragmentSequence:
            // An orphan continuation or a new opener mid-message (RFC 6455 §5.4).
            failConnection(code: .protocolError)

        case .exceededMaxSize:
            // A fragmented message too big to reassemble (RFC 6455 §7.4.1). Failing here, not
            // only dropping it, keeps its later continuations from reading as orphans (1002).
            logger.warning(
                "Fragmented message exceeded max size (\(WebSocketFragmentReassembler.maxFragmentSize))",
                metadata: ["sessionID": .string(sessionID.rawValue)]
            )
            failConnection(code: .messageTooLarge)

        case .invalidUTF8:
            // A text message that isn't UTF-8 fails the connection (RFC 6455 §8.1).
            failConnection(code: .dataInconsistentWithMessage)
        }
    }

    private func enqueueMessage(_ data: Data, kind: WebSocketFrameKind, context: ChannelHandlerContext) {
        // A data frame read after the close (same read) would reach the transport after the
        // session's disconnect, as a message from an unknown session: drop it.
        guard !disconnectEnqueued else { return }
        pendingMessages.append((data, kind))
        noteInboundRead(bytes: data.count)

        if pendingMessages.count >= Self.maxBatchSize {
            flushPendingMessages()
        } else if !flushScheduled {
            flushScheduled = true
            context.eventLoop.execute { [weak self] in
                self?.flushPendingMessages()
            }
        }
    }

    /// Flush all pending messages in a single Task
    private func flushPendingMessages() {
        flushScheduled = false
        guard !pendingMessages.isEmpty else { return }

        let messages = pendingMessages
        pendingMessages = []
        let bytes = messages.reduce(0) { $0 + $1.data.count }

        inbound.enqueue {
            // Delivered (or, for a rejected connection, dropped): off the backlog.
            defer { self.noteInboundDelivered(messages: messages.count, bytes: bytes) }
            // A rejected connection's frames are dropped.
            guard !self.rejection.isSet else { return }
            for message in messages {
                await self.transport.handleIncomingMessage(
                    sessionID: self.sessionID,
                    data: message.data,
                    kind: message.kind
                )
            }
        }
    }

    // MARK: - Inbound backlog (#113)

    /// The outbound `read()`: withheld while reading is stopped at the bound, as NIO's
    /// `BackPressureHandler` does for writability. With `autoRead`, a withheld read is the only
    /// one asked for, so nothing more is read from the socket: TCP backpressure to the client.
    func read(context: ChannelHandlerContext) {
        // A close grace reads past the pause: it discards what it reads (#339).
        guard isInCloseGrace || !inboundBacklogCount.isPaused else {
            inboundReadPending = true
            return
        }
        context.read()
    }

    /// A message was read (it is pending a flush): on the backlog. Frames already decoded from a
    /// read keep coming while paused, so the bound is exceeded by up to one message, plus what
    /// that read decoded. Runs on the event loop.
    private func noteInboundRead(bytes: Int) {
        let counts = inboundBacklogCount.add(bytes: bytes)
        if counts.messages > inboundBacklog.maxQueuedMessages { inboundBacklog.maxQueuedMessages = counts.messages }
        if counts.bytes > inboundBacklog.maxQueuedBytes { inboundBacklog.maxQueuedBytes = counts.bytes }
        profilerCounters?.noteInboundQueued(messages: counts.messages, bytes: counts.bytes)
        guard counts.startedPause else { return }
        inboundPausedSince = eventLoop.now
        inboundBacklog.readPauses += 1
        profilerCounters?.noteInboundReadPauseStarted()
        logger.debug("Inbound backlog bound reached - pausing reads", metadata: [
            "sessionID": .string(sessionID.rawValue),
            "queuedMessages": .stringConvertible(counts.messages),
            "queuedBytes": .stringConvertible(counts.bytes),
        ])
    }

    /// A batch was delivered to the transport (or dropped): off the backlog. Runs on the chain,
    /// any thread; hops to the event loop only when the backlog drained while paused.
    private func noteInboundDelivered(messages: Int, bytes: Int) {
        if inboundBacklogCount.subtract(messages: messages, bytes: bytes) {
            hop {
                self.resumeReadsIfDrained()
                self.inboundBacklogEventForTesting?(.resumeHopRan)
            }
        }
        // After the hop is queued (`hop` queues synchronously): a loop task a test submits once
        // this fires runs after that hop.
        inboundBacklogEventForTesting?(.delivered)
    }

    /// Resumes reading at the low watermark, forwarding the read withheld meanwhile. Runs on
    /// the event loop; a removed handler (no context) forwards nothing.
    private func resumeReadsIfDrained() {
        eventLoop.assertInEventLoop()
        guard inboundBacklogCount.resumeIfDrained() else { return }
        notePauseEnded(at: eventLoop.now)
        guard inboundReadPending, let context else { return }
        inboundReadPending = false
        context.read()
    }

    /// Records the end of a pause (the drain, or the handler's removal). Event loop only.
    private func notePauseEnded(at now: NIODeadline) {
        guard let since = inboundPausedSince else { return }
        inboundPausedSince = nil
        let duration = now - since
        if duration > inboundBacklog.longestPause { inboundBacklog.longestPause = duration }
        profilerCounters?.noteInboundReadPauseEnded(durationMs: Int(duration.nanoseconds / 1_000_000))
    }

    private func handlePing(_ frame: WebSocketFrame, context: ChannelHandlerContext) {
        // Respond with pong containing the same data
        let pongData = frame.unmaskedData
        let pongFrame = WebSocketFrame(fin: true, opcode: .pong, data: pongData)
        context.writeAndFlush(wrapOutboundOut(pongFrame), promise: nil)
    }
    
    /// The peer sent a frame: an outstanding ping is answered and its deadline cancelled. Runs
    /// on the event loop (`channelRead`).
    private func notePeerAlive() {
        guard waitingForPong else { return }
        waitingForPong = false
        pongDeadline?.cancel()
        pongDeadline = nil
    }

    private func handlePong(_ frame: WebSocketFrame, context: ChannelHandlerContext) {
        // `channelRead` already answered the outstanding ping (`notePeerAlive`).
        lastPongTime = .now()
        
        logger.trace(
            "Received pong",
            metadata: [
                "sessionID": .string(sessionID.rawValue),
            ]
        )
    }
    
    // MARK: - Ping/Pong Keepalive
    
    /// The delay of a session's first ping: a stable offset in `(0, pingInterval)` from a hash of
    /// its session ID. Sessions that connect together (a ramp, a reconnect wave) then ping at
    /// different times, and keep those phases, instead of all at once every interval (#108).
    static func initialPingDelay(for sessionID: SessionID) -> TimeAmount {
        // FNV-1a, 64 bit: stable across processes (`hashValue` is seeded per process).
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in sessionID.rawValue.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let interval = UInt64(pingInterval.nanoseconds)
        let millisecond = UInt64(TimeAmount.milliseconds(1).nanoseconds)
        // At least 1 ms: no ping in the same turn as the connect.
        return .nanoseconds(Int64(max(millisecond, hash % interval)))
    }

    /// Schedule the next ping, `delay` from now.
    private func schedulePing(context: ChannelHandlerContext, in delay: TimeAmount = pingInterval) {
        guard !isClosed else { return }
        
        pingTask = context.eventLoop.scheduleTask(in: delay) { [weak self] in
            self?.sendPing()
        }
    }
    
    /// Send a ping frame to the client
    /// Runs on the event loop (a scheduled task).
    private func sendPing() {
        eventLoop.assertInEventLoop()
        guard let context = context, !isClosed else { return }
        
        // Send ping; without a pong within `pongTimeout`, the connection closes.
        waitingForPong = true
        let buffer = context.channel.allocator.buffer(capacity: 0)
        let frame = WebSocketFrame(fin: true, opcode: .ping, data: buffer)
        context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
        pongDeadline?.cancel()
        // pongTimeout < pingInterval (init), so this deadline fires before the next ping.
        pongDeadline = context.eventLoop.scheduleTask(in: pongTimeout) { [weak self] in
            self?.closeIfPongMissing()
        }
        
        logger.trace(
            "Sent ping",
            metadata: [
                "sessionID": .string(sessionID.rawValue),
            ]
        )
        
        // Schedule next ping
        schedulePing(context: context)
    }

    /// Runs on the event loop, `pongTimeout` after a ping: no frame from the peer since, so it is gone.
    private func closeIfPongMissing() {
        eventLoop.assertInEventLoop()
        pongDeadline = nil
        guard waitingForPong, !isClosed else { return }
        profilerCounters?.incrementPongTimeoutCloses()
        noteCloseCause(.pongTimeout, code: .goingAway)
        logger.warning(
            "Pong timeout - closing connection",
            metadata: [
                "sessionID": .string(sessionID.rawValue),
                "pongTimeoutMs": .stringConvertible(pongTimeout.nanoseconds / 1_000_000),
            ]
        )
        closeOnLoop(code: .goingAway)
    }

    private func handleClose(_ frame: WebSocketFrame, context: ChannelHandlerContext) {
        guard !isClosed else {
            // This side's close frame is still being written: the handshake is complete once it
            // is, so no grace follows (#339).
            peerCloseReceived = true
            return
        }
        var payload = frame.unmaskedData

        // Empty payload: reply with empty close, nothing to validate (RFC 6455 §5.5.1).
        guard payload.readableBytes > 0 else {
            isClosed = true
            noteCloseCause(.clientClose, code: nil)
            let f = WebSocketFrame(fin: true, opcode: .connectionClose, data: ByteBuffer())
            _ = context.writeAndFlush(wrapOutboundOut(f))
            closeChannel(context)
            enqueueDisconnect()
            return
        }

        // A 1-byte payload is malformed (RFC 6455 §5.5.1).
        guard payload.readableBytes != 1 else {
            failConnection(code: .protocolError)
            return
        }

        // readableBytes >= 2 (guarded above), so readInteger always succeeds.
        let codeValue = payload.readInteger(as: UInt16.self)!

        // Invalid close code (RFC 6455 §7.4.2).
        guard isValidCloseCode(codeValue) else {
            failConnection(code: .protocolError)
            return
        }

        // Close reason must be valid UTF-8 (RFC 6455 §8.1).
        if payload.readableBytes > 0,
           let reasonBytes = payload.readBytes(length: payload.readableBytes),
           String(bytes: reasonBytes, encoding: .utf8) == nil
        {
            failConnection(code: .dataInconsistentWithMessage)
            return
        }

        // Valid close: record the client's code, reply with 1000.
        noteCloseCause(.clientClose, code: WebSocketErrorCode(codeNumber: Int(codeValue)))
        isClosed = true
        var buf = context.channel.allocator.buffer(capacity: 2)
        buf.write(webSocketErrorCode: .normalClosure)
        let replyFrame = WebSocketFrame(fin: true, opcode: .connectionClose, data: buf)
        _ = context.writeAndFlush(wrapOutboundOut(replyFrame))
        closeChannel(context)
        enqueueDisconnect()
    }

    private func isValidCloseCode(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1014:
            return true
        case 3000...4999:
            return true
        default:
            return false
        }
    }

    // MARK: - Outbound

    /// Sends one message to the client, in a text or a binary frame as `kind` says. Callable
    /// from any thread: off the event loop it hops there, and the closed check runs in the same
    /// loop task as the write, so a send that races the handler's removal writes nothing. Calls
    /// from one thread keep their order.
    func send(_ buffer: ByteBuffer, kind: WebSocketFrameKind) {
        if eventLoop.inEventLoop {
            sendOnLoop(buffer, kind: kind)
        } else {
            hop { self.sendOnLoop(buffer, kind: kind) }
        }
    }

    private func sendOnLoop(_ buffer: ByteBuffer, kind: WebSocketFrameKind) {
        eventLoop.assertInEventLoop()
        guard let context = context, !isClosed else { return }
        let frame = WebSocketFrame(fin: true, opcode: Self.opcode(for: kind), data: buffer)
        context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
        if !context.channel.isWritable {
            noteBufferedBytes(context: context)
        }
    }

    /// The data frame opcode for a message of `kind`.
    static func opcode(for kind: WebSocketFrameKind) -> WebSocketOpcode {
        switch kind {
        case .text: return .text
        case .binary: return .binary
        }
    }

    /// Samples the channel's outbound buffer: what flushes could not hand to the socket. Read
    /// from the channel (`bufferedWritableBytes`), not counted here.
    private func noteBufferedBytes(context: ChannelHandlerContext) {
        guard let bytes = try? context.channel.syncOptions?.getOption(.bufferedWritableBytes) else { return }
        if bytes > sendBacklog.maxBufferedBytes { sendBacklog.maxBufferedBytes = bytes }
        profilerCounters?.noteSendBufferedBytes(bytes)
        if sendBacklogBound.maxBytes > 0, bytes > sendBacklogBound.maxBytes {
            closeForBacklog(.bytes(bytes))
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        let writable = context.channel.isWritable
        noteWritability(writable, at: eventLoop.now)
        if !writable {
            noteBufferedBytes(context: context)
        }
        context.fireChannelWritabilityChanged()
    }

    /// Opens an unwritable episode on the first `false`, closes it on the next `true`. Times
    /// come from the event loop's clock, so an embedded loop's tests control them.
    private func noteWritability(_ writable: Bool, at now: NIODeadline) {
        if !writable {
            guard unwritableSince == nil else { return }
            unwritableSince = now
            sendBacklog.unwritableEpisodes += 1
            profilerCounters?.noteSendUnwritableEpisodeStarted()
            let limit = sendBacklogBound.maxUnwritable
            // Also while a close handshake waits: its frame may never be written (#61).
            if limit > .zero, context != nil, !channelCloseRequested {
                unwritableDeadline = eventLoop.scheduleTask(in: limit) { [weak self] in
                    guard let self else { return }
                    self.unwritableDeadline = nil
                    // Cancelled tasks don't run; the check covers a cancel that came too late.
                    guard self.unwritableSince != nil else { return }
                    self.closeForBacklog(.unwritable(limit))
                }
            }
        } else if let since = unwritableSince {
            unwritableSince = nil
            unwritableDeadline?.cancel()
            unwritableDeadline = nil
            let duration = now - since
            if duration > sendBacklog.longestUnwritable { sendBacklog.longestUnwritable = duration }
            profilerCounters?.noteSendUnwritableEpisodeEnded(durationMs: Int(duration.nanoseconds / 1_000_000))
        }
    }

    /// Closes the session over its send backlog bound (#61 step 3, option A): a 4008 close frame,
    /// then the channel at once. The close frame queues behind the backlog it reacts to, so the
    /// channel is not kept open for its write: a client that isn't draining usually sees the TCP
    /// close (1006), not 4008. The profiler count and the warning are the record.
    ///
    /// A close handshake already started (a transport close of a stalled client, whose close
    /// frame waits behind the backlog) doesn't disarm it: the channel is closed without a second
    /// close frame. Counted once per session.
    private func closeForBacklog(_ breach: SendBacklogBreach) {
        eventLoop.assertInEventLoop()
        guard let context = context, !channelCloseRequested else { return }
        sendBacklogBreach = breach
        profilerCounters?.incrementSendBacklogCloses()
        switch breach {
        case .bytes: noteCloseCause(.backlogBytes, code: SendBacklogBound.closeCode)
        case .unwritable: noteCloseCause(.backlogUnwritable, code: SendBacklogBound.closeCode)
        }
        var metadata: Logger.Metadata = [
            "sessionID": .string(sessionID.rawValue),
            "maxBytes": .stringConvertible(sendBacklogBound.maxBytes),
            "maxUnwritableMs": .stringConvertible(sendBacklogBound.maxUnwritable.nanoseconds / 1_000_000),
        ]
        switch breach {
        case .bytes(let bytes): metadata["bufferedBytes"] = .stringConvertible(bytes)
        case .unwritable(let time): metadata["unwritableMs"] = .stringConvertible(time.nanoseconds / 1_000_000)
        }
        metadata["closeHandshakeStarted"] = .stringConvertible(isClosed)
        logger.warning("Send backlog bound exceeded - closing connection", metadata: metadata)
        if !isClosed {
            isClosed = true
            var buffer = context.channel.allocator.buffer(capacity: 2)
            buffer.write(webSocketErrorCode: SendBacklogBound.closeCode)
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: buffer)), promise: nil)
        }
        closeFrameDeadline?.cancel()  // this close doesn't wait for a frame
        closeFrameDeadline = nil
        closeGraceDeadline?.cancel()
        closeGraceDeadline = nil
        closeChannel(context)
    }

    /// Closes the WebSocket connection (a close frame, then the channel). Callable from any
    /// thread, like `send`; a close after the handler's removal does nothing. With a positive
    /// `grace`, the channel closes up to `grace` after the frame is written (#339).
    func close(code: WebSocketErrorCode = .normalClosure, reason: String = "", grace: TimeAmount? = nil) {
        if eventLoop.inEventLoop {
            closeOnLoop(code: code, reason: reason, grace: grace)
        } else {
            hop { self.closeOnLoop(code: code, reason: reason, grace: grace) }
        }
    }

    private func closeOnLoop(code: WebSocketErrorCode, reason: String = "", grace: TimeAmount? = nil) {
        eventLoop.assertInEventLoop()
        guard let context = context, !isClosed else { return }
        isClosed = true
        // The pong timeout decided its cause before calling here; otherwise the transport asked.
        noteCloseCause(.serverClose, code: code)

        // The reason is already at most 123 UTF-8 bytes (`SessionClose`).
        var buffer = context.channel.allocator.buffer(capacity: 2 + reason.utf8.count)
        buffer.write(webSocketErrorCode: code)
        buffer.writeString(reason)
        let frame = WebSocketFrame(fin: true, opcode: .connectionClose, data: buffer)
        // Bounded (#229): a frame that isn't written in time closes the channel without it.
        closeFrameDeadline = eventLoop.scheduleTask(in: closeFrameTimeout) { [weak self] in
            guard let self else { return }
            self.closeFrameDeadline = nil
            guard !self.channelCloseRequested, let context = self.context else { return }
            self.profilerCounters?.incrementCloseFrameTimeouts()
            self.logger.warning(
                "Close frame not written in time; closing the channel",
                metadata: [
                    "sessionID": .string(self.sessionID.rawValue),
                    "closeFrameTimeoutMs": .stringConvertible(self.closeFrameTimeout.nanoseconds / 1_000_000),
                ]
            )
            self.closeChannel(context)
        }
        context.writeAndFlush(wrapOutboundOut(frame)).whenComplete { [weak self] result in
            guard let self else { return }
            self.closeFrameDeadline?.cancel()
            self.closeFrameDeadline = nil
            guard !self.channelCloseRequested else { return }
            if case .success = result, let grace, grace > .zero, !self.peerCloseReceived, self.context != nil, !self.decoderFailed {
                self.beginCloseGrace(grace, context: context)
            } else {
                self.closeChannel(context)
            }
        }
    }

    /// Starts the grace once this side's close frame is written: the channel stays open for up
    /// to `grace`, read and discarded, until the client's close frame (#339). A read withheld
    /// by the inbound pause (#113) is forwarded now: the frames a lagging client sent before it
    /// saw the close are the ones that would otherwise sit unread.
    private func beginCloseGrace(_ grace: TimeAmount, context: ChannelHandlerContext) {
        eventLoop.assertInEventLoop()
        isInCloseGrace = true
        closeGraceDeadline = eventLoop.scheduleTask(in: grace) { [weak self] in
            guard let self else { return }
            self.closeGraceDeadline = nil
            guard !self.channelCloseRequested, let context = self.context else { return }
            self.logger.debug("Close grace ended without the client's close frame", metadata: [
                "sessionID": .string(self.sessionID.rawValue),
                "closeGraceMs": .stringConvertible(grace.nanoseconds / 1_000_000),
            ])
            self.closeChannel(context)
        }
        if inboundReadPending {
            inboundReadPending = false
            context.read()
        }
    }

    /// A frame read during the close grace: the client's close frame ends it, and so does a frame
    /// that is not masked (RFC 6455 §5.1) or has RSV bits set (§5.2), as on the open path; data frames are discarded (no
    /// message reaches the transport); pings are answered with pong (RFC 6455 §5.5.2). Inbound,
    /// nothing is kept, so memory doesn't grow; each frame is bounded by the decoder's maximum
    /// frame size, and the total by the grace's length times the read rate. Outbound, at most
    /// one pong is being written and one more payload waits (`answerPingInGrace`). No frame cap
    /// ends the grace early: a close at once with data still arriving is the RST this grace avoids.
    private func handleFrameInCloseGrace(_ frame: WebSocketFrame, context: ChannelHandlerContext) {
        // A protocol violation ends the grace. No second close frame goes out (this side's is
        // written), and the close's cause stays the one already recorded.
        if frame.maskKey == nil || frame.rsv1 || frame.rsv2 || frame.rsv3 {
            closeGraceDeadline?.cancel()
            closeGraceDeadline = nil
            guard !channelCloseRequested else { return }
            closeChannel(context)
            return
        }
        switch frame.opcode {
        case .connectionClose:
            closeGraceDeadline?.cancel()
            closeGraceDeadline = nil
            guard !channelCloseRequested else { return }
            closeChannel(context)
        case .binary, .text, .continuation:
            closeGraceDiscardedFramesForTesting += 1
        case .ping:
            // RFC 6455 §5.5.2: a pong is required unless a close was already received.
            guard !channelCloseRequested else { break }
            answerPingInGrace(frame.unmaskedData, context: context)
        default:
            break
        }
    }

    /// The pong of the grace's latest ping that is waiting for the one being written.
    private var gracePongQueued: ByteBuffer?
    /// A grace pong was written and its write isn't complete (an unwritable channel).
    private var gracePongInFlight = false

    /// Answers a ping in the grace with a bounded outbound: one pong is written at a time, and
    /// pings read while it is unwritten leave only the latest payload, which is sent when it
    /// completes (RFC 6455 §5.5.3: an endpoint may answer only the most recent ping).
    private func answerPingInGrace(_ payload: ByteBuffer, context: ChannelHandlerContext) {
        guard !gracePongInFlight else {
            gracePongQueued = payload
            return
        }
        gracePongInFlight = true
        let pong = WebSocketFrame(fin: true, opcode: .pong, data: payload)
        context.writeAndFlush(wrapOutboundOut(pong)).whenComplete { [weak self] _ in
            guard let self else { return }
            self.gracePongInFlight = false
            guard let next = self.gracePongQueued else { return }
            self.gracePongQueued = nil
            guard !self.channelCloseRequested, let context = self.context else { return }
            self.answerPingInGrace(next, context: context)
        }
    }
}
