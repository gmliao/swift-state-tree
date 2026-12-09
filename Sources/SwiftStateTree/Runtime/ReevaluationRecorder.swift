import Foundation
import Logging

// MARK: - ReevaluationRecorder Actor

/// Records inputs and outputs for deterministic re-evaluation as a 3.0 log
/// (`ReevaluationRecordLog`), streamed to a spool file while the land runs (#245).
///
/// - Memory: one pending record (the open turn's calls, merged) and a write buffer, nothing per
///   tick. The pending record is closed (appended to the buffer as one `turn` record) when a call
///   names a newer tick, when the keeper ends a turn (`recordTick(_:endsTurn:)`, `endTurn()`;
///   tickless lands only), at `save`, and by the backstop. The buffer goes to the writer's queue
///   at 64 KiB, 1 s after its first record, and at close. The timer never closes the pending
///   record, so split points follow the calls, never wall time: two recordings that make the
///   same calls in the same order are byte-identical (#327; `ReevaluationRecordLog` says when
///   the keeper's order is fixed).
/// - Spool file: `sst-record-<landType>-<landID>-<pid>-<UUID>.sstr`, opened when the metadata is
///   set, in `spoolDirectory`, else `REEVALUATION_SPOOL_DIR`, else the temporary directory.
///   `save(to:)` closes the log and moves the file to its path; a recorder released without a
///   save deletes it. A process that dies leaves it, readable up to its last complete record.
/// - Write errors stop the recording (one warning) and never reach the land (#263).
public actor ReevaluationRecorder {
    /// The buffer size that hands the buffer to the writer.
    static let writeBufferLimit = 64 * 1024
    /// How long after its first record the buffer is handed over at the latest.
    static let flushDelay: Duration = .seconds(1)
    /// Merged calls after which the pending record is closed without a signal: a deterministic
    /// memory bound for a caller that misses one. A tick land's tick stays far below it.
    static let backstopMergedCalls = 65536

    private enum Phase {
        case recording
        /// Stopped on an encode or write error: later records are dropped, and `save` moves the
        /// file (cut at its last complete record) and throws.
        case stopped(reason: String)
        /// A `save` is closing the log.
        case closing
        /// The log is closed (footer written, or stopped) but moving it failed: it is still at
        /// the spool path, and the next `save` retries the move.
        case moveFailed(stoppedReason: String?)
        case saved(path: String)
        /// A `save` threw; every later `save` throws the same.
        case closeFailed(reason: String)
    }

    private var metadata: ReevaluationRecordMetadata?
    private let schemaFingerprint: String?
    private let flushInterval: Int64
    private let spoolDirectory: URL?
    private let makeSink: (@Sendable (URL) throws -> any ReevaluationRecordSink)?
    private let logger: Logger

    private var phase: Phase = .recording
    private var writer: ReevaluationRecordWriter?
    private var spoolURL: URL?
    private var stateWriter: ReevaluationRecordWriter?
    private var stateSpoolURL: URL?
    /// Records submitted before the metadata (and so the file) exists, with their turn ends.
    private var beforeHeader: [(record: ReevaluationTickRecord, endsTurn: Bool)] = []
    /// The open turn's calls, merged, not yet in the buffer.
    private var pending: ReevaluationTickRecord?
    /// Calls merged into `pending`.
    private var pendingCalls = 0
    /// Tests: run the timer's body after every call (the timer firing at every point).
    private var forcesTimerFlushAfterEverySubmit = false
    /// Times the backstop closed the pending record (it warns on the first).
    package private(set) var backstopClosesForTesting = 0
    private var buffer: [UInt8] = []
    private var flushScheduled = false
    private var turnCount = 0
    private var maxTickId: Int64 = -1
    private var syncStreamCount = 0
    private var legacyModel: ReevaluationLegacyFrameModel?
    /// Times a write failure was logged (at most once per recorder).
    package private(set) var writeFailureWarnings = 0

    /// Line format of the state JSONL side file.
    private struct RecordedStateLine: Codable {
        let tickId: Int64
        let stateSnapshot: StateSnapshot
    }

    /// Tests: recorders created inside `$recordsLegacyFramesForTesting.withValue(true)` also
    /// build the 2.6 frames (`legacyFramesForTesting()`), from their first call.
    @TaskLocal package static var recordsLegacyFramesForTesting = false

    /// - Parameter schemaFingerprint: the land's record schema fingerprint, written into the
    ///   record's metadata in place of the caller's (#521 D15).
    public init(
        flushInterval: Int64 = 60,
        spoolDirectory: URL? = nil,
        logger: Logger? = nil,
        schemaFingerprint: String? = nil
    ) {
        self.schemaFingerprint = schemaFingerprint
        self.flushInterval = flushInterval
        self.legacyModel = Self.recordsLegacyFramesForTesting ? ReevaluationLegacyFrameModel() : nil
        self.spoolDirectory = spoolDirectory
        self.makeSink = nil
        self.logger = logger ?? createColoredLogger(
            loggerIdentifier: "com.swiftstatetree.runtime",
            scope: "ReevaluationRecorder"
        )
    }

    /// A recorder writing to sinks `makeSink` creates (tests: a failing sink).
    package init(
        spoolDirectory: URL? = nil,
        logger: Logger? = nil,
        makeSink: @escaping @Sendable (URL) throws -> any ReevaluationRecordSink
    ) {
        self.schemaFingerprint = nil
        self.flushInterval = 60
        self.spoolDirectory = spoolDirectory
        self.makeSink = makeSink
        self.logger = logger ?? createColoredLogger(
            loggerIdentifier: "com.swiftstatetree.runtime",
            scope: "ReevaluationRecorder"
        )
    }

    deinit {
        switch phase {
        case .recording, .stopped:
            writer?.discard()
            stateWriter?.discard()
        case .closing, .moveFailed, .saved, .closeFailed:
            break
        }
    }

    /// Set record metadata (required before saving). The version is stamped as
    /// `ReevaluationRecordVersion.current`: the hashes this recorder receives are this build's.
    /// The first call opens the spool file and writes the header; a later call writes another
    /// header, which replaces the first on read.
    ///
    /// `keepingVersion`: the metadata's own version is kept instead. For a conversion that only
    /// changes a record's representation (a JSON record written as a 3.x one): its content is
    /// the source's, recorded under the source version's rules, and stamping this build's
    /// version would make a reader apply a newer version's rules to it. The version is taken
    /// as given, unchecked (nil, malformed or unreadable included): the caller checks that this
    /// build reads it (`ReevaluationRecordVersion.isReadable`). It labels the whole log, turns
    /// already written included, since the last header gives the log its version: call it
    /// once, before the first turn. With it, `numbersFromJSON` is kept too, so a record converted
    /// from JSON keeps its allowance (#1203); without it, the mark is dropped: a fresh
    /// recording's numbers are this build's own.
    public func setMetadata(_ metadata: ReevaluationRecordMetadata, keepingVersion: Bool = false) {
        let stamped = keepingVersion
            ? metadata.stamped(version: metadata.version, schemaFingerprint: schemaFingerprint)
            : metadata.stampedWithCurrentVersion(schemaFingerprint: schemaFingerprint)
        self.metadata = stamped
        guard case .recording = phase else { return }
        if writer == nil {
            guard openSpool(for: stamped) else { return }
            enqueue(ReevaluationRecordLog.preamble)
        }
        appendRecord(.header(stamped))
        let early = beforeHeader
        beforeHeader = []
        for entry in early {
            submit(entry.record, endsTurn: entry.endsTurn)
        }
    }

    public func getMetadata() -> ReevaluationRecordMetadata? {
        metadata
    }

    /// The spool file this recorder writes to (nil before the metadata is set).
    public func getSpoolPath() -> String? {
        spoolURL?.path
    }

    /// Record actions and client events for a specific tick (legacy path).
    ///
    /// - Parameters:
    ///   - sequenceBeforeInputs: Sequence watermark captured before pending inputs were processed (live ticks only).
    ///   - sequenceBeforeTickHandler: Sequence watermark captured before the tick handler ran (live ticks only).
    ///   - rejected: A tick land's inputs whose handler refused them (`validate` threw, #586).
    public func record(
        tickId: Int64,
        actions: [ReevaluationRecordedAction],
        clientEvents: [ReevaluationRecordedClientEvent],
        lifecycleEvents: [ReevaluationRecordedLifecycleEvent],
        serverInputs: [ReevaluationRecordedServerInput] = [],
        sequenceBeforeInputs: Int64? = nil,
        sequenceBeforeTickHandler: Int64? = nil,
        rejected: [Int64] = []
    ) {
        legacyModel?.record(
            tickId: tickId, actions: actions, clientEvents: clientEvents, lifecycleEvents: lifecycleEvents,
            serverInputs: serverInputs,
            sequenceBeforeInputs: sequenceBeforeInputs, sequenceBeforeTickHandler: sequenceBeforeTickHandler,
            rejected: rejected
        )
        submit(ReevaluationTickRecord(
            tickId: tickId,
            actions: actions,
            clientEvents: clientEvents,
            lifecycleEvents: lifecycleEvents,
            sequenceBeforeInputs: sequenceBeforeInputs,
            sequenceBeforeTickHandler: sequenceBeforeTickHandler,
            serverInputs: serverInputs,
            rejected: rejected
        ))
    }

    public func recordLifecycleEvent(_ event: ReevaluationRecordedLifecycleEvent) {
        legacyModel?.recordLifecycleEvent(event)
        submit(ReevaluationTickRecord(tickId: event.tickId, lifecycleEvents: [event]))
    }

    /// Set the per-tick state hash (live ground truth).
    public func setStateHash(tickId: Int64, stateHash: String) {
        legacyModel?.setStateHash(tickId: tickId, stateHash: stateHash)
        submit(ReevaluationTickRecord(tickId: tickId, stateHash: stateHash))
    }

    /// Record a full state snapshot for a specific tick (debug-only, enabled via
    /// ENABLE_STATE_SNAPSHOT_RECORDING), streamed to the `-state.jsonl` side file.
    public func recordStateSnapshot(tickId: Int64, stateSnapshot: StateSnapshot) {
        writeStateLine(tickId: tickId, snapshot: stateSnapshot)
    }

    /// Record server events emitted for a specific tick. Appended to the tick's events: a tick
    /// whose outputs are flushed twice (after an action and at the tick) keeps both lists, and
    /// a legacy tickless land keeps every pass's (2.6 kept only the last list).
    public func recordServerEvents(tickId: Int64, events: [ReevaluationRecordedServerEvent]) {
        legacyModel?.recordServerEvents(tickId: tickId, events: events)
        submit(ReevaluationTickRecord(tickId: tickId, serverEvents: events))
    }

    /// Records everything one keeper turn produced for `record.tickId`, in one call.
    ///
    /// Inputs and server events are appended to the tick's; the state hash, snapshot and
    /// sequence watermarks are set when present. A record for an older tick (a late sync entry)
    /// is its own `turn` record, which the reader merges into that tick. With `endsTurn` (a
    /// tickless land's keeper turn ends with this call) the pending record is closed after it.
    public func recordTick(_ record: ReevaluationTickRecord, endsTurn: Bool = false) {
        legacyModel?.recordTick(record)
        submit(record, endsTurn: endsTurn)
    }

    /// A tickless land's keeper turn has ended: closes the pending record, if any, as one `turn`
    /// record. A tick land doesn't call it; a newer tick closes its pending record.
    public func endTurn() {
        guard case .recording = phase else { return }
        guard metadata != nil, writer != nil else {
            if let last = beforeHeader.indices.last { beforeHeader[last].endsTurn = true }
            return
        }
        writePending()
        // The closed turn is in the buffer: the timer hands it over within the flush delay
        // even if no call follows (a timer that fired mid-turn left nothing scheduled).
        scheduleFlush()
        runForcedTimerFlush()
    }

    /// Kept for callers; the log is flushed by size and time, not by tick count.
    public func flushIfNeeded(currentTick: Int64) async throws {}

    /// Closes the log and moves it to `filePath` (replacing a file there), with the state side
    /// file next to it when snapshots were recorded. Later records are dropped. With
    /// `pendingSubmissions` > 0 (the shutdown drain ran out of time) the footer says the record
    /// is incomplete. Throws when the metadata was never set, or when the recording stopped on a
    /// write error (the file, cut at its last complete record, is moved anyway).
    public func save(to filePath: String, pendingSubmissions: Int = 0) async throws {
        guard metadata != nil, let writer else {
            throw NSError(domain: "ReevaluationRecorder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Re-evaluation record metadata must be set before saving"
            ])
        }
        switch phase {
        case .saved(let path):
            guard path != filePath else { return }
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: filePath) { try fileManager.removeItem(atPath: filePath) }
            try fileManager.copyItem(atPath: path, toPath: filePath)
            return
        case .closing:
            throw NSError(domain: "ReevaluationRecorder", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Re-evaluation record is already being saved"
            ])
        case .closeFailed(let reason):
            throw Self.stoppedError(reason)
        case .moveFailed(let stoppedReason):
            phase = .closing
            try await finishClosed(writer, at: filePath, stoppedReason: stoppedReason)
            return
        case .recording, .stopped:
            break
        }
        // An encode failure of the pending turn or the footer stops the recording here, and the
        // phase is checked again after each: a record missing a turn never gets a complete footer.
        if case .recording = phase {
            writePending()
        }
        if case .recording = phase {
            appendRecord(footer(complete: pendingSubmissions == 0, pendingSubmissions: pendingSubmissions))
        }
        handOffBuffer()
        var stoppedReason: String?
        if case .stopped(let reason) = phase {
            stoppedReason = reason
        }
        phase = .closing
        try await finishClosed(writer, at: filePath, stoppedReason: stoppedReason)
    }

    /// Moves the closed log to `filePath` and sets the phase from the outcome; throws when the
    /// record is not completely saved there.
    private func finishClosed(_ writer: ReevaluationRecordWriter, at filePath: String, stoppedReason: String?) async throws {
        do {
            // Throws a write error that reached the writer after the recording's last check,
            // also one on the final buffer or the footer (after moving the file, cut).
            try await writer.finish(movingTo: filePath)
        } catch let error as ReevaluationRecordWriteError {
            let reason = stoppedReason ?? "\(error)"
            if stoppedReason == nil {
                writeFailureWarnings += 1
                logger.warning("Re-evaluation record save failed: \(error)")
            }
            phase = .closeFailed(reason: reason)
            throw Self.stoppedError(reason)
        } catch {
            // The move failed: the log is still at the spool path, so a later save can retry.
            logger.warning("Re-evaluation record could not be moved to \(filePath): \(error)")
            phase = .moveFailed(stoppedReason: stoppedReason)
            throw error
        }
        if let stoppedReason {
            phase = .closeFailed(reason: stoppedReason)
            try? await stateWriter?.finish(movingTo: Self.statePath(for: filePath))
            throw Self.stoppedError(stoppedReason)
        }
        phase = .saved(path: filePath)
        // The record is saved; the state side file (debug only) may still fail on its own.
        try await stateWriter?.finish(movingTo: Self.statePath(for: filePath))
    }

    private static func stoppedError(_ reason: String) -> NSError {
        NSError(domain: "ReevaluationRecorder", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Re-evaluation recording stopped: \(reason); saved up to the last complete record"
        ])
    }

    /// The record as a file would hold it now, without changing the recorder: the written
    /// bytes, then the buffer and the pending record, then a footer marked incomplete (only in
    /// this copy). After a save, the saved file.
    public func encode() throws -> Data {
        try encodeCopy(complete: false)
    }

    private func encodeCopy(complete: Bool) throws -> Data {
        guard metadata != nil else {
            throw NSError(domain: "ReevaluationRecorder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Re-evaluation record metadata must be set before encoding"
            ])
        }
        if case .saved(let path) = phase {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        }
        handOffBuffer()
        var bytes = try writer?.contents() ?? []
        if case .recording = phase {
            if let pending {
                bytes += try ReevaluationRecordLog.framed(.turn(pending))
            }
            var copyFooter = footer(complete: complete, pendingSubmissions: nil)
            if let pending {
                copyFooter.turnCount = turnCount + 1
                copyFooter.maxTickId = max(maxTickId, pending.tickId)
                copyFooter.syncStreamCount = syncStreamCount + pending.syncOutputs.count + pending.syncMarkers.count
            }
            bytes += try ReevaluationRecordLog.framed(copyFooter)
        }
        return Data(bytes)
    }

    /// Every recorded frame, rebuilt from the log as a reader would (for tests and debugging).
    public func getAllFrames() -> [ReevaluationTickFrame] {
        var assembler = ReevaluationFrameAssembler()
        if metadata != nil, let bytes = try? encode(),
           let records = try? ReevaluationRecordLogReader.records(Array(bytes)) {
            for record in records { assembler.add(record) }
        }
        for entry in beforeHeader { assembler.add(entry.record) }
        return assembler.finished()
    }

    // MARK: Testing

    /// Writes the record as `save(to:)` would close it, to `path`, and keeps recording: for
    /// tests that save one live recorder several times.
    package func saveCopyForTesting(to path: String) throws {
        try encodeCopy(complete: true).write(to: URL(fileURLWithPath: path))
    }

    /// Closes and deletes the spool files of a recorder that was not saved, and returns once they
    /// are gone: for tests that remove the spool directory right after. A recorder's `deinit`
    /// does the same on the writer's queue without waiting, and where an open file can't be
    /// deleted (NTFS refuses a file whose handle lacks `FILE_SHARE_DELETE`; POSIX unlinks it) a
    /// directory removed in that window fails with access denied (#971). Does nothing for a
    /// recorder that is already closed or saved.
    package func discardSpoolForTesting() async {
        switch phase {
        case .recording, .stopped:
            break
        case .closing, .moveFailed, .saved, .closeFailed:
            return
        }
        // `closing` keeps a call that runs while this one awaits from writing to a closed file.
        phase = .closing
        try? await writer?.finish(movingTo: nil)
        try? await stateWriter?.finish(movingTo: nil)
        phase = .closeFailed(reason: "discarded for testing")
    }

    /// The record in the 2.6 JSON shape (`recordMetadata`, `tickFrames`): for tests that edit a
    /// record by hand and read it back through `JSONReevaluationSource`.
    package func encodeJSONViewForTesting() throws -> Data {
        guard let metadata else {
            throw NSError(domain: "ReevaluationRecorder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Re-evaluation record metadata must be set before encoding"
            ])
        }
        struct View: Encodable {
            let recordMetadata: ReevaluationRecordMetadata
            let tickFrames: [ReevaluationTickFrame]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(View(recordMetadata: metadata, tickFrames: getAllFrames()))
    }

    /// Starts building the 2.6 frames from the same calls (the round-trip test compares them
    /// with the log).
    package func recordLegacyFramesForTesting() {
        legacyModel = ReevaluationLegacyFrameModel()
    }

    /// The 2.6 frames of the calls since `recordLegacyFramesForTesting()`.
    package func legacyFramesForTesting() -> [ReevaluationTickFrame] {
        legacyModel?.frames() ?? []
    }

    /// What the recorder holds in memory: buffered bytes and pending or pre-header records.
    package func bufferedStateForTesting() -> (bufferBytes: Int, pendingRecords: Int) {
        (buffer.count, (pending == nil ? 0 : 1) + beforeHeader.count)
    }

    /// Ends the turn and hands the buffer to the writer now (tests).
    package func flushForTesting() {
        writePending()
        handOffBuffer()
    }

    /// What the flush timer does when it fires, now, its schedule included (tests).
    package func timerFlushForTesting() {
        timerFlush()
    }

    /// Whether the flush timer is armed (tests).
    package func flushScheduledForTesting() -> Bool {
        flushScheduled
    }

    /// Runs the flush timer's body after every call from now on: the timer firing between any
    /// two calls, without timing (tests).
    package func forceTimerFlushAfterEverySubmitForTesting() {
        forcesTimerFlushAfterEverySubmit = true
    }

    // MARK: Internals

    private func submit(_ record: ReevaluationTickRecord, endsTurn: Bool = false) {
        guard case .recording = phase else { return }
        var record = record
        if let snapshot = record.stateSnapshot {
            writeStateLine(tickId: record.tickId, snapshot: snapshot)
            record.stateSnapshot = nil
        }
        guard metadata != nil, writer != nil else {
            beforeHeader.append((record, endsTurn))
            return
        }
        if let current = pending {
            if record.tickId == current.tickId {
                pending = current.merging(record)
                pendingCalls += 1
            } else if record.tickId > current.tickId {
                writePending()
                pending = record
                pendingCalls = 1
            } else {
                appendTurn(record)
            }
        } else {
            pending = record
            pendingCalls = 1
        }
        if endsTurn {
            writePending()
        } else if pendingCalls >= Self.backstopMergedCalls {
            backstopClosesForTesting += 1
            if backstopClosesForTesting == 1 {
                logger.warning("Re-evaluation recorder closed a turn after \(Self.backstopMergedCalls) merged calls without an end-of-turn signal")
            }
            writePending()
        }
        scheduleFlush()
        runForcedTimerFlush()
    }

    private func runForcedTimerFlush() {
        if forcesTimerFlushAfterEverySubmit { timerFlushBody() }
    }

    private func writePending() {
        pendingCalls = 0
        if let current = pending {
            pending = nil
            appendTurn(current)
        }
    }

    private func appendTurn(_ record: ReevaluationTickRecord) {
        turnCount += 1
        maxTickId = max(maxTickId, record.tickId)
        syncStreamCount += record.syncOutputs.count + record.syncMarkers.count
        // Written after the header (`submit` holds turns until it is), so an entry leaves out the
        // encoding the header in force already gives (#700 K1a).
        let header = metadata?.effectivePayloadEncoding ?? .json
        appendRecord(.turn(record.payloadEncodings(strippedAgainst: header)))
    }

    private func appendRecord(_ record: ReevaluationLogRecord) {
        do {
            buffer += try ReevaluationRecordLog.framed(record)
        } catch {
            stop(reason: "encoding a \(record.kind.rawValue) record failed: \(error)")
            return
        }
        if buffer.count >= Self.writeBufferLimit {
            handOffBuffer()
        }
    }

    private func enqueue(_ bytes: [UInt8]) {
        buffer += bytes
    }

    private func handOffBuffer() {
        guard !buffer.isEmpty else { return }
        writer?.append(buffer)
        buffer = []
    }

    private func scheduleFlush() {
        guard !flushScheduled, !buffer.isEmpty || pending != nil else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await safeTaskSleep(for: Self.flushDelay)
            await self?.timerFlush()
        }
    }

    private func timerFlush() {
        flushScheduled = false
        timerFlushBody()
    }

    /// Hands the closed records to the writer. The pending record stays: closing it here would
    /// split a turn at a point set by wall time (#327).
    private func timerFlushBody() {
        guard case .recording = phase else { return }
        handOffBuffer()
    }

    private func footer(complete: Bool, pendingSubmissions: Int?) -> ReevaluationLogRecord {
        var record = ReevaluationLogRecord(kind: .footer)
        record.complete = complete
        record.maxTickId = maxTickId
        record.turnCount = turnCount
        record.syncStreamCount = syncStreamCount
        record.pendingSubmissions = (pendingSubmissions ?? 0) > 0 ? pendingSubmissions : nil
        return record
    }

    private func openSpool(for metadata: ReevaluationRecordMetadata) -> Bool {
        let directory = spoolDirectory
            ?? EnvHelpers.getEnvString(key: EnvKeys.Runtime.reevaluationSpoolDir, defaultValue: "")
                .nonEmpty.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let name = "sst-record-\(Self.fileSafe(metadata.landType))-\(Self.fileSafe(metadata.landID))"
            + "-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))"
        let url = directory.appendingPathComponent(name + ".sstr")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sink = try makeSink?(url) ?? ReevaluationRecordFileSink(url: url)
            writer = ReevaluationRecordWriter(label: "swiftstatetree.record.\(name)", sink: sink) { [weak self] error in
                Task { await self?.writeFailed(error) }
            }
            spoolURL = url
            logger.info("Re-evaluation record spooling to \(url.path)")
            return true
        } catch {
            stop(reason: "opening \(url.path) failed: \(error)")
            return false
        }
    }

    private func writeFailed(_ error: any Error) {
        stop(reason: "writing \(spoolURL?.path ?? "the record") failed: \(error)")
    }

    private func stop(reason: String) {
        guard case .recording = phase else { return }
        phase = .stopped(reason: reason)
        // The buffer holds complete records: keep them (a writer that failed drops them).
        handOffBuffer()
        pending = nil
        beforeHeader = []
        writeFailureWarnings += 1
        logger.warning("Re-evaluation recording stopped, the land keeps running: \(reason)")
    }

    private func writeStateLine(tickId: Int64, snapshot: StateSnapshot) {
        guard case .recording = phase else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var line = try? encoder.encode(RecordedStateLine(tickId: tickId, stateSnapshot: snapshot)) else { return }
        line.append(UInt8(ascii: "\n"))
        if stateWriter == nil {
            let directory = spoolURL?.deletingLastPathComponent() ?? spoolDirectory ?? FileManager.default.temporaryDirectory
            let base = spoolURL?.deletingPathExtension().lastPathComponent ?? "sst-record-\(UUID().uuidString.prefix(8))"
            let url = directory.appendingPathComponent(base + "-state.jsonl")
            guard let sink = try? ReevaluationRecordFileSink(url: url) else { return }
            stateSpoolURL = url
            stateWriter = ReevaluationRecordWriter(label: "swiftstatetree.record.state.\(base)", sink: sink) { _ in }
        }
        stateWriter?.append(Array(line))
    }

    /// The state side file of a record at `path`: `x.sstr` / `x.json` → `x-state.jsonl`.
    static func statePath(for path: String) -> String {
        for suffix in [".sstr", ".json"] where path.hasSuffix(suffix) {
            return String(path.dropLast(suffix.count)) + "-state.jsonl"
        }
        return path + "-state.jsonl"
    }

    private static func fileSafe(_ text: String) -> String {
        String(text.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }.prefix(48))
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

extension ReevaluationRecordLogReader {
    /// The `turn` records of `bytes`, in file order, up to the last complete record.
    static func records(_ bytes: [UInt8]) throws -> [ReevaluationTickRecord] {
        var offset = ReevaluationRecordLog.preamble.count
        var result: [ReevaluationTickRecord] = []
        while bytes.count - offset >= 4 {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
                | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let start = offset + 4
            guard bytes.count - start >= length else { break }
            let record = try CanonicalMessagePack.decode(ReevaluationLogRecord.self, from: Array(bytes[start..<(start + length)]))
            if let tick = record.tickRecord { result.append(tick) }
            offset = start + length
        }
        return result
    }
}

// MARK: - The 2.6 frame model (tests)

/// How the 2.6 recorder built frames from the same calls, kept for the round-trip test.
struct ReevaluationLegacyFrameModel: Sendable {
    private var frames2: [ReevaluationTickFrame] = []
    private var currentFrame: ReevaluationTickFrame?
    private var currentTickId: Int64 = -1

    private mutating func frame(for tickId: Int64) -> ReevaluationTickFrame {
        if tickId != currentTickId {
            if let frame = currentFrame { frames2.append(frame) }
            currentTickId = tickId
            currentFrame = ReevaluationFrameAssembler.empty(tickId)
        }
        return currentFrame ?? ReevaluationFrameAssembler.empty(tickId)
    }

    mutating func record(
        tickId: Int64,
        actions: [ReevaluationRecordedAction],
        clientEvents: [ReevaluationRecordedClientEvent],
        lifecycleEvents: [ReevaluationRecordedLifecycleEvent],
        serverInputs: [ReevaluationRecordedServerInput],
        sequenceBeforeInputs: Int64?,
        sequenceBeforeTickHandler: Int64?,
        rejected: [Int64]
    ) {
        let frame = frame(for: tickId)
        currentFrame = frame.replacing(
            actions: frame.actions + actions,
            clientEvents: frame.clientEvents + clientEvents,
            lifecycleEvents: frame.lifecycleEvents + lifecycleEvents,
            sequenceBeforeInputs: sequenceBeforeInputs,
            sequenceBeforeTickHandler: sequenceBeforeTickHandler,
            serverInputs: frame.serverInputs + serverInputs,
            rejected: frame.rejected + rejected
        )
    }

    mutating func recordLifecycleEvent(_ event: ReevaluationRecordedLifecycleEvent) {
        let frame = frame(for: event.tickId)
        currentFrame = frame.replacing(lifecycleEvents: frame.lifecycleEvents + [event])
    }

    mutating func setStateHash(tickId: Int64, stateHash: String) {
        currentFrame = frame(for: tickId).replacing(stateHash: .some(stateHash))
    }

    mutating func recordServerEvents(tickId: Int64, events: [ReevaluationRecordedServerEvent]) {
        currentFrame = frame(for: tickId).replacing(serverEvents: events)
    }

    mutating func recordTick(_ record: ReevaluationTickRecord) {
        if record.tickId == currentTickId, let frame = currentFrame {
            currentFrame = frame.merging(record)
        } else if record.tickId > currentTickId || currentFrame == nil {
            if let frame = currentFrame { frames2.append(frame) }
            currentTickId = record.tickId
            currentFrame = ReevaluationFrameAssembler.empty(record.tickId).merging(record)
        } else if let index = frames2.lastIndex(where: { $0.tickId == record.tickId }) {
            frames2[index] = frames2[index].merging(record)
        } else {
            frames2.append(ReevaluationFrameAssembler.empty(record.tickId).merging(record))
        }
    }

    func frames() -> [ReevaluationTickFrame] {
        (frames2 + (currentFrame.map { [$0] } ?? [])).sorted { $0.tickId < $1.tickId }
    }
}
