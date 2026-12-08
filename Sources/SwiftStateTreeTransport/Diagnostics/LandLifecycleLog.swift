// Sources/SwiftStateTreeTransport/Diagnostics/LandLifecycleLog.swift
//
// An opt-in JSON-lines log of land instances: created, removed by ID, destroyed.

import Foundation
import Logging
import SwiftStateTree

/// One line of the land lifecycle log.
public struct LandLifecycleRecord: Codable, Sendable, Equatable {
    public enum Event: String, Codable, Sendable {
        /// The instance was published under its land ID (joins reach it from now on).
        case created
        /// The instance was detached from its land ID (`LandManager.detachLand`, or the first
        /// step of a land stop, the admin API's delete, #102). It isn't destroyed by this: it
        /// logs `destroyed` when its own destruction ends (a stop runs it next).
        case removed
        /// The instance's destruction ended (its `onLandDestroyed` reached the manager).
        case destroyed
    }

    public let event: Event
    public let landID: String
    public let landType: String
    /// Process-monotonic: each published instance gets the next number, across every
    /// `LandManager` sharing the log. A land recreated under the same ID gets a new one.
    public let instance: UInt64
    /// The instance's epoch in its `LandManager` (unique per manager only).
    public let epoch: UInt64
    /// Why the destruction started, on `destroyed` lines only.
    public let cause: LandDestructionCause?
    /// Wall clock, milliseconds since 1970: the base of the transport profile's `ts`.
    public let wallMs: Int64
    /// `ProcessInfo.systemUptime`, nanoseconds: a monotonic clock (CLOCK_MONOTONIC on Linux).
    public let uptimeNs: UInt64
}

/// Why a session's connection closed (`SessionLifecycleRecord.cause`), as its host decided.
public enum SessionCloseCause: String, Codable, Sendable, Hashable {
    /// No frame from the peer within the pong timeout after a ping (close code 1001).
    case pongTimeout
    /// The send backlog bound, by buffered bytes (4008).
    case backlogBytes
    /// The send backlog bound, by time unwritable (4008).
    case backlogUnwritable
    /// The client sent a close frame (its code).
    case clientClose
    /// A server-side close the transport requested (`Transport.closeSession`), with its code:
    /// a join error, a kick, a shutdown. The reason isn't distinguished further.
    case serverClose
    /// The connection ended with no close decided before: a TCP reset or EOF from the peer.
    case connectionLost
    /// The server closed the connection on another error (a protocol or decode error).
    case error
}

/// A session line of the lifecycle log:
/// - `sessionOpened`: written by the connection's host when its session handler is added, after
///   the WebSocket upgrade and before the transport sees the connection, so it precedes every
///   other line of the session, never-joined sessions included;
/// - `sessionJoined`: written by the land's adapter when a join completes;
/// - `syncLagCloseDecided`: written by the land's adapter when it decides a sync-lag close
///   (4010, 4011; 4012 is reserved, no longer sent since #535), once
///   per decision, as the adapter's close counters count it. The close itself can still be superseded (the connection is lost first,
///   a new connection takes the session, or the host already decided another close), so the
///   session's `sessionClosed` says how it ended;
/// - `sessionClosed`: written by the connection's host when it decides the close.
///
/// Joined by `sessionID`, unique per connection under NIO hosting (a UUID per upgrade).
/// Pair them by `sessionID` in any order but `sessionOpened` first: a close is decided on the
/// event loop, while a join read before it may still complete in its land after the close line.
/// A session's close applies to every join with its `sessionID`.
public struct SessionLifecycleRecord: Codable, Sendable, Equatable {
    public enum Event: String, Codable, Sendable {
        case sessionOpened
        case sessionJoined
        case syncLagCloseDecided
        case sessionClosed
    }

    public let event: Event
    public let sessionID: String
    /// `sessionJoined` only.
    public let playerID: String?
    /// `sessionJoined` only: the land ID, and the land instance's lifecycle number.
    public let landID: String?
    public let instance: UInt64?
    /// `sessionClosed` only.
    public let cause: SessionCloseCause?
    /// `sessionClosed`: the WebSocket close code sent or received, when there is one.
    /// `syncLagCloseDecided`: the close code decided.
    public let code: Int?
    /// `sessionOpened` only: the peer's address and port, when the channel knows them (absent
    /// when the peer went away during the upgrade, or for a non-IP address).
    public let peerHost: String?
    public let peerPort: Int?
    public let wallMs: Int64
    public let uptimeNs: UInt64
}

/// Writes `LandLifecycleRecord` and `SessionLifecycleRecord` lines. Off by default: `LandManager` logs only when
/// `LAND_LIFECYCLE_LOG_PATH` names a file (`shared`), or when a test installs a log.
///
/// The level filter of the server's logger doesn't apply: measurement runs use
/// `LOG_LEVEL=error`, and enabling this log must not change that configuration.
/// Each line is written synchronously, from the manager's synchronous segment that publishes
/// or removes the instance; lands are created and destroyed rarely, so the cost is one small
/// write per event and nothing on the sync or tick paths.
///
/// A failed write never reaches the caller: the first one disables the log, with one error
/// line. (`FileHandle.write(_:)` would terminate the process on a full disk.) Errors, not
/// warnings, since runs use `LOG_LEVEL=error` and the lost data must show.
///
/// The file is opened in append mode, so processes sharing one path never overwrite each
/// other's lines; each process numbers its instances from 1, so a reader tells processes
/// apart by a path per process, or by the order of `created` lines.
public final class LandLifecycleLog: @unchecked Sendable {
    private let lock = NSLock()
    private let write: @Sendable (String) throws -> Void
    private let close: @Sendable () -> Void
    private var disabled = false
    private var lastInstance: UInt64 = 0
    private static let logger = Logger(label: "com.swiftstatetree.transport.lifecycle-log")
    /// Where the failed write's error line goes (`logger`, or a test's).
    private let errorLogger: Logger
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// A log that hands each line (without its newline) to `write`; `close` runs once, when a
    /// failed write disables it, and `errorLogger` gets the one error line it writes then.
    init(
        write: @escaping @Sendable (String) throws -> Void,
        close: @escaping @Sendable () -> Void = {},
        errorLogger: Logger = LandLifecycleLog.logger
    ) {
        self.write = write
        self.close = close
        self.errorLogger = errorLogger
    }

    /// Whether a failed write has disabled this log.
    var isDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return disabled
    }

    /// The process's log: the file `LAND_LIFECYCLE_LOG_PATH` names, or `nil` when unset.
    public static let shared: LandLifecycleLog? = fromEnvironment(ProcessInfo.processInfo.environment)

    /// A log appending to the file `LAND_LIFECYCLE_LOG_PATH` names in `environment` (created
    /// if missing), or `nil` when the key is unset or empty, or when the file can't be opened;
    /// that last case logs one error naming the path.
    static func fromEnvironment(_ environment: [String: String]) -> LandLifecycleLog? {
        guard let path = EnvHelpers.getEnvStringOptional(
            key: TransportEnvKeys.landLifecycleLogPath,
            environment: environment
        ) else {
            return nil
        }
        // `fopen(_, "ab")`, not `open(2)` with a mode: both create the file if missing and append,
        // but `open` is not portable. The Windows CRT rejects the POSIX `0o644` mode and aborts
        // the process, even for a valid path. The `b` (ignored on POSIX) keeps Windows from
        // writing "\r\n" for each "\n".
        guard let file = fopen(path, "ab") else {
            let reason = String(cString: strerror(errno))
            logger.error("Land lifecycle log disabled: \(TransportEnvKeys.landLifecycleLogPath) can't be opened", metadata: [
                "path": .string(path),
                "error": .string(reason),
            ])
            return nil
        }
        guard let stream = AppendStream(file) else {
            logger.error("Land lifecycle log disabled: \(TransportEnvKeys.landLifecycleLogPath) can't be opened", metadata: [
                "path": .string(path),
                "error": .string("setvbuf failed"),
            ])
            return nil
        }
        return LandLifecycleLog(
            write: { line in try stream.writeLine(line) },
            close: { stream.close() }
        )
    }

    /// The next process-monotonic instance number.
    func nextInstance() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        lastInstance += 1
        return lastInstance
    }

    func log(
        _ event: LandLifecycleRecord.Event,
        landID: LandID,
        instance: UInt64,
        epoch: Epoch,
        cause: LandDestructionCause? = nil
    ) {
        let record = LandLifecycleRecord(
            event: event,
            landID: landID.stringValue,
            landType: landID.landType,
            instance: instance,
            epoch: epoch.rawValue,
            cause: cause,
            wallMs: Self.wallMs(),
            uptimeNs: Self.uptimeNs()
        )
        append(record)
    }

    /// A session's connection is open (upgraded), from the peer at `peerHost`:`peerPort` when
    /// known. Both or neither: a peer without a port isn't written.
    package func logSessionOpened(sessionID: SessionID, peerHost: String?, peerPort: Int?) {
        let peer = peerHost.flatMap { host in peerPort.map { (host, $0) } }
        appendSession(.sessionOpened, sessionID, peerHost: peer?.0, peerPort: peer?.1)
    }

    /// A session's join completed: it is a member of the land instance from now on.
    func logSessionJoined(sessionID: SessionID, playerID: PlayerID, landID: String, instance: UInt64?) {
        appendSession(.sessionJoined, sessionID, playerID: playerID.rawValue, landID: landID, instance: instance)
    }

    /// A land decided a sync-lag close of a session with `code`; see `syncLagCloseDecided`.
    func logSyncLagCloseDecided(sessionID: SessionID, code: UInt16) {
        appendSession(.syncLagCloseDecided, sessionID, code: Int(code))
    }

    /// A session's connection closes, with the cause its host decided.
    public func logSessionClosed(sessionID: SessionID, cause: SessionCloseCause, code: Int?) {
        appendSession(.sessionClosed, sessionID, cause: cause, code: code)
    }

    private func appendSession(
        _ event: SessionLifecycleRecord.Event,
        _ sessionID: SessionID,
        playerID: String? = nil,
        landID: String? = nil,
        instance: UInt64? = nil,
        cause: SessionCloseCause? = nil,
        code: Int? = nil,
        peerHost: String? = nil,
        peerPort: Int? = nil
    ) {
        append(SessionLifecycleRecord(
            event: event,
            sessionID: sessionID.rawValue,
            playerID: playerID,
            landID: landID,
            instance: instance,
            cause: cause,
            code: code,
            peerHost: peerHost,
            peerPort: peerPort,
            wallMs: Self.wallMs(),
            uptimeNs: Self.uptimeNs()
        ))
    }

    private static func wallMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }

    private static func uptimeNs() -> UInt64 {
        UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
    }

    /// A file opened for appending, flushed after every line, and a failed write throws
    /// (`FileHandle.write(_:)` would terminate the process). The stream is fully buffered with a
    /// buffer far larger than a line, so each line reaches the file in one `write` from the
    /// flush; processes sharing a path then never interleave inside a line. (Unbuffered stdio
    /// doesn't promise that: some C libraries write in chunks.) A line longer than the buffer
    /// may be split. Callers serialize access; `LandLifecycleLog.append` holds its lock.
    private final class AppendStream: @unchecked Sendable {
        private static let bufferSize = 64 * 1024
        private var file: UnsafeMutablePointer<FILE>?
        // Our own buffer: with a `nil` buffer some C libraries ignore the size.
        private var buffer: UnsafeMutablePointer<CChar>?

        /// `nil` when the buffer can't be set up; the file is closed then.
        init?(_ file: UnsafeMutablePointer<FILE>) {
            let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: Self.bufferSize)
            guard setvbuf(file, buffer, _IOFBF, Self.bufferSize) == 0 else {
                fclose(file)
                buffer.deallocate()
                return nil
            }
            self.file = file
            self.buffer = buffer
        }

        deinit { close() }

        func writeLine(_ line: String) throws {
            guard let file else { throw POSIXError(.EBADF) }
            let bytes = Array((line + "\n").utf8)
            guard fwrite(bytes, 1, bytes.count, file) == bytes.count, fflush(file) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        func close() {
            guard let file else { return }
            self.file = nil
            fclose(file)
            // After the close: the stream may flush into the buffer until then.
            buffer?.deallocate()
            buffer = nil
        }
    }

    private func append<Record: Encodable>(_ record: Record) {
        let failure: (any Error)? = lock.withLock {
            guard !disabled,
                  let data = try? encoder.encode(record),
                  let line = String(data: data, encoding: .utf8) else {
                return nil
            }
            do {
                try write(line)
                return nil
            } catch {
                disabled = true
                close()
                return error
            }
        }
        // A log handler is the server's code: it runs after the lock, never under it.
        if let failure {
            errorLogger.error("Land lifecycle log disabled: a write failed; later events are not logged", metadata: [
                "error": .string(String(describing: failure)),
            ])
        }
    }
}
