// Tests/SwiftStateTreeTests/ReplaySequenceWatermarkTests.swift
//
// Re-evaluation must reproduce server-event `sequence` values exactly.
// Live mode records two per-tick watermarks of the shared sequence counter
// (before inputs, before the tick handler); replay restores them.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

// MARK: - Test State, Payloads, Resolvers

@StateNodeBuilder
struct WatermarkTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0

    @Sync(.broadcast)
    var total: Int = 0

    /// Tick id at which each action executed, in execution order.
    @Sync(.broadcast)
    var actionTicks: [Int] = []

    public init() {}
}

@Payload
struct WatermarkEmitAction: ActionPayload {
    typealias Response = WatermarkAck
    let amount: Int
}

@Payload
struct WatermarkThrowingAction: ActionPayload {
    typealias Response = WatermarkAck
    let amount: Int
}

@Payload
struct WatermarkGatedAction: ActionPayload {
    typealias Response = WatermarkAck
    let amount: Int
}

@Payload
struct WatermarkAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct WatermarkActionEvent: ServerEventPayload {
    let amount: Int
}

@Payload
struct WatermarkTickEvent: ServerEventPayload {
    let tick: Int
}

@Payload
struct WatermarkJoinEvent: ServerEventPayload {
    let player: String
}

@Payload
struct WatermarkInitEvent: ServerEventPayload {
    let value: Int
}

struct WatermarkResolverFailure: Error {}

@PlainData
struct WatermarkResolverOutput: ResolverOutput {
    let value: Int
}

/// Resolver that always throws: the action has already taken a sequence number and is never recorded.
@PlainData
struct WatermarkThrowingResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = WatermarkResolverOutput

    func resolve(_ deps: NoServices) async throws -> WatermarkResolverOutput {
        throw WatermarkResolverFailure()
    }
}

/// Test-controlled gate: the caller signals entry and then waits until the test releases it.
///
/// One use per gate: once entered or released it stays so. `resolver` is shared by every test
/// in the process (it has one user, `WatermarkGatedResolver`'s test).
final class WatermarkGate: @unchecked Sendable {
    /// Gate used by `WatermarkGatedResolver` (resolvers are static, so the gate is shared).
    static let resolver = WatermarkGate()

    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var nextWaiter = 0
    private var enteredWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var registrationObserver: AsyncStream<Void>.Continuation?

    func enterAndWait() async {
        let toResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
            entered = true
            let waiters = Array(enteredWaiters.values)
            enteredWaiters = [:]
            return waiters
        }
        toResume.forEach { $0.resume(returning: true) }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if released { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Waits until code under test enters the gate, at most `deadline`. A gate never entered
    /// records an issue at the caller's line, naming `step`, and returns `false`. The entry wait
    /// itself ignores cancellation, and a suite's time limit can't end it, so this bound is what
    /// turns a hold that never fires into a failure. The caller decides what follows: a test
    /// that would next await something only the entry unblocks returns on `false`.
    func waitUntilEntered(
        _ step: String? = nil,
        deadline: Duration = TestBounds.hang,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Bool {
        let id: Int = lock.withLock {
            nextWaiter += 1
            return nextWaiter
        }
        let outcome = await raceDeadline(deadline) { await self.waitForEntry(id) }
        if case .finished(.success(true)) = outcome { return true }
        // Timed out: the wait is removed and resumed, so neither it nor its task outlives
        // this call.
        let stale = lock.withLock { enteredWaiters.removeValue(forKey: id) }
        stale?.resume(returning: false)
        let what = step.map { ": \($0)" } ?? ""
        Issue.record("WatermarkGate never entered within \(deadline)\(what)", sourceLocation: sourceLocation)
        return false
    }

    /// Tests of the gate itself: entry waits still registered.
    var registeredEntryWaitsForTesting: Int { lock.withLock { enteredWaiters.count } }
    /// Whether any caller has entered the gate (#996: a resolver that must never start).
    var hasEnteredForTesting: Bool { lock.withLock { entered } }

    /// Tests of the gate itself: `observer` gets one element per entry wait that registers.
    func observeRegistrationsForTesting(_ observer: AsyncStream<Void>.Continuation) {
        lock.withLock { registrationObserver = observer }
    }

    /// Registers entry wait `id`: `true` on entry, `false` once `waitUntilEntered` removes it.
    private func waitForEntry(_ id: Int) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let (enteredNow, observer): (Bool, AsyncStream<Void>.Continuation?) = lock.withLock {
                if entered { return (true, nil) }
                enteredWaiters[id] = continuation
                return (false, registrationObserver)
            }
            if enteredNow { continuation.resume(returning: true) }
            observer?.yield()
        }
    }

    func release() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            released = true
            let waiters = releaseWaiters
            releaseWaiters = []
            return waiters
        }
        toResume.forEach { $0.resume() }
    }
}

/// Resolver that completes only when the test releases `WatermarkGate.resolver`.
@PlainData
struct WatermarkGatedResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = WatermarkResolverOutput

    func resolve(_ deps: NoServices) async throws -> WatermarkResolverOutput {
        await WatermarkGate.resolver.enterAndWait()
        return WatermarkResolverOutput(value: 7)
    }
}

// MARK: - Land Definitions

private func makeWatermarkTestDefinition(
    emitOnInitialize: Bool = false,
    emitFromTickHandler: Bool = true
) -> LandDefinition<WatermarkTestState> {
    Land("watermark-test", using: WatermarkTestState.self) {
        ServerEvents {
            Register(WatermarkActionEvent.self)
            Register(WatermarkTickEvent.self)
            Register(WatermarkJoinEvent.self)
            Register(WatermarkInitEvent.self)
        }

        Rules {
            OnJoin { _, ctx in
                ctx.emitEvent(WatermarkJoinEvent(player: ctx.playerID.rawValue), to: .all)
            }

            HandleAction(WatermarkEmitAction.self) {
                state, action, ctx in
                state.total += action.amount
                state.actionTicks.append(Int(ctx.tickId ?? -1))
                ctx.emitEvent(WatermarkActionEvent(amount: action.amount), to: .all)
                return WatermarkAck(ok: true)
            }

            HandleAction(WatermarkThrowingAction.self).prepare { _, _, _ in WatermarkThrowingResolver() } apply: {
                state, action, _, ctx in
                state.total += action.amount
                ctx.emitEvent(WatermarkActionEvent(amount: action.amount), to: .all)
                return WatermarkAck(ok: true)
            }

            HandleAction(WatermarkGatedAction.self).prepare { _, _, _ in WatermarkGatedResolver() } apply: {
                state, action, _, ctx in
                state.total += action.amount
                state.actionTicks.append(Int(ctx.tickId ?? -1))
                ctx.emitEvent(WatermarkActionEvent(amount: action.amount), to: .all)
                return WatermarkAck(ok: true)
            }
        }

        Lifetime {
            OnInitialize { _, ctx in
                if emitOnInitialize {
                    ctx.emitEvent(WatermarkInitEvent(value: 1), to: .all)
                }
            }
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                if emitFromTickHandler {
                    ctx.emitEvent(WatermarkTickEvent(tick: state.ticks), to: .all)
                }
            }
        }
    }
}

private func makeTicklessWatermarkDefinition() -> LandDefinition<WatermarkTestState> {
    Land("watermark-tickless-test", using: WatermarkTestState.self) {
        ServerEvents {
            Register(WatermarkActionEvent.self)
            Register(WatermarkJoinEvent.self)
        }
        Rules {
            HandleAction(WatermarkEmitAction.self) {
                state, action, ctx in
                state.total += action.amount
                ctx.emitEvent(WatermarkActionEvent(amount: action.amount), to: .all)
                return WatermarkAck(ok: true)
            }
        }
    }
}

// MARK: - Helpers

private let watermarkLandID = "watermark-test:local"

private func watermarkMetadata(landType: String = "watermark-test") -> ReevaluationRecordMetadata {
    ReevaluationRecordMetadata(
        landID: watermarkLandID,
        landType: landType,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        metadata: [:],
        landDefinitionID: landType,
        rngSeed: DeterministicSeed.fromLandID(watermarkLandID),
        version: ReevaluationRecordVersion.current,
        // A record written by hand carries the land's fingerprint, as a recorder writes it (#521 D15).
        schemaFingerprint: try? ReevaluationSchemaFingerprint.compute(
            for: landType == makeTicklessWatermarkDefinition().id ? makeTicklessWatermarkDefinition() : makeWatermarkTestDefinition()
        )
    )
}

private func tempRecordPath(_ name: String) -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("watermark-\(name)-\(UUID().uuidString).json")
        .path
}

/// Write a record file the same way `ReevaluationRecorder.save` does.
private func writeRecordFile(
    metadata: ReevaluationRecordMetadata,
    frames: [ReevaluationTickFrame],
    to path: String
) throws {
    struct RecordFile: Codable {
        let recordMetadata: ReevaluationRecordMetadata
        let tickFrames: [ReevaluationTickFrame]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(RecordFile(recordMetadata: metadata, tickFrames: frames))
    try data.write(to: URL(fileURLWithPath: path))
}

private func emitActionEnvelope(_ amount: Int) -> ActionEnvelope {
    ActionEnvelope(
        typeIdentifier: String(describing: WatermarkEmitAction.self),
        payload: AnyCodable(WatermarkEmitAction(amount: amount))
    )
}

private func recordedAction(sequence: Int64, amount: Int, resolvedAtTick: Int64) -> ReevaluationRecordedAction {
    ReevaluationRecordedAction(
        kind: "action",
        sequence: sequence,
        typeIdentifier: String(describing: WatermarkEmitAction.self),
        payload: try! RecordPayloadEncoding.canonicalJSON(WatermarkEmitAction(amount: amount)),
        payloadEncoding: .json,
        playerID: "p1",
        clientID: "c1",
        sessionID: "s1",
        resolverOutputs: [:],
        resolvedAtTick: resolvedAtTick
    )
}

/// Wire type name the runtime records for a server event (the "Event" suffix is dropped).
private func eventType(_ payload: some ServerEventPayload) -> String {
    AnyServerEvent(payload).type
}

private func recordedEvent(
    sequence: Int64,
    tickId: Int64,
    _ payload: some ServerEventPayload
) -> ReevaluationRecordedServerEvent {
    ReevaluationRecordedServerEvent(
        kind: "serverEvent",
        sequence: sequence,
        tickId: tickId,
        typeIdentifier: eventType(payload),
        payload: AnyCodable(payload),
        target: ReevaluationEventTargetRecord(kind: "all", ids: [])
    )
}

private actor CollectingSink: ReevaluationSink {
    private(set) var events: [ReevaluationRecordedServerEvent] = []

    func onEmittedServerEvents(tickId: Int64, events: [ReevaluationRecordedServerEvent]) async {
        self.events.append(contentsOf: events)
    }
}

/// Records the events each turn hands over, in emit order (#546 L2d: a live keeper's transport
/// runs its sync phase in turn).
private final class RecordingTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var entries: [String] = []
    var sent: [String] { lock.withLock { entries } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = events.map { item in
            let payload = (try? encoder.encode(item.event.payload)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return "\(item.event.type):\(payload)"
        }
        lock.withLock { entries.append(contentsOf: encoded) }
        return InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

private func makeLiveKeeper(
    definition: LandDefinition<WatermarkTestState>,
    recording: Bool = true,
    transport: LandKeeperTransport? = nil
) async -> LandKeeper<WatermarkTestState> {
    let keeper = LandKeeper<WatermarkTestState>(
        definition: definition,
        initialState: WatermarkTestState(),
        enableLiveStateHashRecording: recording,
        autoStartLoops: false,
        landID: watermarkLandID,
        transport: transport
    )
    if let recorder = await keeper.getReevaluationRecorder() {
        await recorder.setMetadata(watermarkMetadata(landType: definition.id))
    }
    return keeper
}

private func serverEvents(in frames: [ReevaluationTickFrame]) -> [ReevaluationRecordedServerEvent] {
    frames.flatMap { $0.serverEvents }.sorted { $0.sequence < $1.sequence }
}

// MARK: - Tests

@Suite("Replay sequence watermark", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct ReplaySequenceWatermarkTests {

    // Test 1
    @Test("Replay restores both watermarks: item-phase and tick-handler events get recorded sequences")
    func craftedWatermarksAreRestored() async throws {
        let frame = ReevaluationTickFrame(
            tickId: 0,
            actions: [recordedAction(sequence: 3, amount: 2, resolvedAtTick: -1)],
            clientEvents: [],
            lifecycleEvents: [],
            serverEvents: [],
            sequenceBeforeInputs: 10,
            sequenceBeforeTickHandler: 15
        )
        let source = JSONReevaluationSource(metadata: watermarkMetadata(), frames: [frame])
        let sink = CollectingSink()
        let keeper = LandKeeper<WatermarkTestState>(
            reevaluating: makeWatermarkTestDefinition(),
            initialState: WatermarkTestState(),
            source: source,
            sink: sink,
            landID: watermarkLandID
        )

        await keeper.stepTickOnce()

        let events = await sink.events
        #expect(events.map(\.sequence) == [10, 15])
        #expect(events.map(\.typeIdentifier) == [
            eventType(WatermarkActionEvent(amount: 2)),
            eventType(WatermarkTickEvent(tick: 1)),
        ])
    }

    // Test 2
    @Test("Record and replay: action, join and tick-handler events match including sequence")
    func recordAndReplayMatchesSequences() async throws {
        let definition = makeWatermarkTestDefinition()
        let keeper = await makeLiveKeeper(definition: definition)
        let path = tempRecordPath("roundtrip")
        defer { try? FileManager.default.removeItem(atPath: path) }

        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        await keeper.stepTickOnce()
        for tick in 0..<6 {
            for n in 0..<(tick % 3) {
                _ = try await keeper.handleActionEnvelope(
                    emitActionEnvelope(tick * 10 + n),
                    playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
                )
            }
            if tick == 2 {
                try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) }
            }
            await keeper.stepTickOnce()
        }

        let recorder = try #require(await keeper.getReevaluationRecorder())
        let frames = await recorder.getAllFrames()
        #expect(frames.allSatisfy { $0.sequenceBeforeInputs != nil && $0.sequenceBeforeTickHandler != nil })
        try await recorder.save(to: path)

        let sink = CollectingSink()
        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: WatermarkTestState(),
            recordFilePath: path,
            sink: sink
        )

        #expect(result.serverEventMismatches.isEmpty)
        let replayed = await sink.events.sorted { $0.sequence < $1.sequence }
        let recorded = serverEvents(in: frames)
        #expect(!recorded.isEmpty)
        #expect(replayed.map(\.sequence) == recorded.map(\.sequence))
        #expect(replayed.map(\.tickId) == recorded.map(\.tickId))
        #expect(replayed.map(\.typeIdentifier) == recorded.map(\.typeIdentifier))
    }

    // Test 3
    @Test("A throwing resolver consumes a sequence number without being recorded; replay still matches")
    func throwingResolverStillMatches() async throws {
        let definition = makeWatermarkTestDefinition()
        let keeper = await makeLiveKeeper(definition: definition)
        let path = tempRecordPath("throwing")
        defer { try? FileManager.default.removeItem(atPath: path) }

        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(1),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        await keeper.stepTickOnce()

        let throwing = ActionEnvelope(
            typeIdentifier: String(describing: WatermarkThrowingAction.self),
            payload: AnyCodable(WatermarkThrowingAction(amount: 100))
        )
        do {
            _ = try await keeper.handleActionEnvelope(
                throwing,
                playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
            )
            Issue.record("Expected the resolver to throw")
        } catch let ResolverExecutionError.resolverFailed(_, underlyingError) {
            #expect(underlyingError is WatermarkResolverFailure)
        }

        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(2),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()

        let recorder = try #require(await keeper.getReevaluationRecorder())
        try await recorder.save(to: path)

        // The failed action took exactly one number that appears nowhere in the record.
        let frames = await recorder.getAllFrames()
        let recordedSequences = Set(
            frames.flatMap { frame in
                frame.actions.map(\.sequence)
                    + frame.clientEvents.map(\.sequence)
                    + frame.lifecycleEvents.map(\.sequence)
                    + frame.serverEvents.map(\.sequence)
            }
        )
        let highest = try #require(recordedSequences.max())
        let gaps = (0...highest).filter { !recordedSequences.contains($0) }
        #expect(gaps.count == 1)

        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.tickHashes == result.recordedStateHashes)
    }

    // Test 4
    @Test("A resolver that completes ticks after arrival: replay still matches")
    func lateResolverStillMatches() async throws {
        let definition = makeWatermarkTestDefinition()
        let keeper = await makeLiveKeeper(definition: definition)
        let path = tempRecordPath("late-resolver")
        defer { try? FileManager.default.removeItem(atPath: path) }

        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        await keeper.stepTickOnce()

        let gated = ActionEnvelope(
            typeIdentifier: String(describing: WatermarkGatedAction.self),
            payload: AnyCodable(WatermarkGatedAction(amount: 50))
        )
        let gatedTask = Task {
            try await keeper.handleActionEnvelope(
                gated,
                playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
            )
        }
        // The gated action has taken its sequence number once the resolver is entered.
        guard await WatermarkGate.resolver.waitUntilEntered() else { return }

        // Inputs arriving while the gated resolver is pending take later sequence numbers.
        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(3),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()

        WatermarkGate.resolver.release()
        _ = try await gatedTask.value
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()

        let liveState = await keeper.currentState()
        #expect(liveState.total == 53)
        // The action that arrived after the gated one ran first; the gated one ran ticks later.
        #expect(liveState.actionTicks.count == 2)
        if liveState.actionTicks.count == 2 {
            #expect(liveState.actionTicks[1] > liveState.actionTicks[0])
        }

        let recorder = try #require(await keeper.getReevaluationRecorder())
        let actions = await recorder.getAllFrames().flatMap(\.actions)
        let gatedRecord = try #require(actions.first { $0.typeIdentifier == String(describing: WatermarkGatedAction.self) })
        let laterRecord = try #require(actions.first { $0.typeIdentifier == String(describing: WatermarkEmitAction.self) })
        // Numbered first, resolved later.
        #expect(gatedRecord.sequence < laterRecord.sequence)
        #expect(gatedRecord.resolvedAtTick > laterRecord.resolvedAtTick)
        try await recorder.save(to: path)

        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.tickHashes == result.recordedStateHashes)
    }

    // Test 5
    @Test("Watermarks survive every recorder rebuild and the JSON round trip")
    func watermarksSurviveRecorderAndRoundTrip() async throws {
        let recorder = ReevaluationRecorder()
        await recorder.setMetadata(watermarkMetadata())
        let lifecycle = ReevaluationRecordedLifecycleEvent(
            kind: "join", sequence: 0, tickId: 4, playerID: "p1", clientID: "c1", sessionID: "s1",
            deviceID: nil, isGuest: nil, metadata: [:], resolverOutputs: [:], resolvedAtTick: 3
        )

        // Live order within one tick: inputs, state hash, server events, end-of-tick record.
        await recorder.record(tickId: 4, actions: [recordedAction(sequence: 1, amount: 1, resolvedAtTick: 3)], clientEvents: [], lifecycleEvents: [])
        await recorder.setStateHash(tickId: 4, stateHash: "abc")
        await recorder.recordServerEvents(tickId: 4, events: [recordedEvent(sequence: 2, tickId: 4, WatermarkTickEvent(tick: 1))])
        await recorder.record(
            tickId: 4, actions: [], clientEvents: [], lifecycleEvents: [],
            sequenceBeforeInputs: 1, sequenceBeforeTickHandler: 2
        )
        // Rebuilds after the watermarks were written must keep them.
        await recorder.recordLifecycleEvent(lifecycle)
        await recorder.setStateHash(tickId: 4, stateHash: "def")
        await recorder.recordServerEvents(tickId: 4, events: [recordedEvent(sequence: 2, tickId: 4, WatermarkTickEvent(tick: 1))])
        await recorder.record(tickId: 4, actions: [], clientEvents: [], lifecycleEvents: [])

        let frame = try #require(await recorder.getAllFrames().first)
        #expect(frame.sequenceBeforeInputs == 1)
        #expect(frame.sequenceBeforeTickHandler == 2)
        #expect(frame.stateHash == "def")
        #expect(frame.actions.count == 1)
        #expect(frame.lifecycleEvents.count == 1)

        let path = tempRecordPath("codable")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await recorder.save(to: path)
        try ReevaluationRecordFile.convertToJSONViewForTesting(atPath: path)
        let raw = try String(contentsOfFile: path, encoding: .utf8)
        #expect(raw.contains("\"sequenceBeforeInputs\""))
        #expect(raw.contains("\"sequenceBeforeTickHandler\""))

        let source = try JSONReevaluationSource(filePath: path)
        let watermarks = try await source.getSequenceWatermarks(for: 4)
        #expect(watermarks == ReevaluationSequenceWatermarks(beforeInputs: 1, beforeTickHandler: 2))
        #expect(try await source.getSequenceWatermarks(for: 5) == nil)
    }

    // Test 6
    @Test("Legacy recording without watermark fields decodes and replays with the old sequence drift")
    func legacyRecordingDecodesAndReplays() async throws {
        let definition = makeWatermarkTestDefinition()
        let keeper = await makeLiveKeeper(definition: definition)
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        let recorder = try #require(await keeper.getReevaluationRecorder())

        // Strip the watermark keys to simulate a recording made before this change.
        let data = try await recorder.encodeJSONViewForTesting()
        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var frames = try #require(json["tickFrames"] as? [[String: Any]])
        for i in frames.indices {
            frames[i].removeValue(forKey: "sequenceBeforeInputs")
            frames[i].removeValue(forKey: "sequenceBeforeTickHandler")
        }
        json["tickFrames"] = frames
        let path = tempRecordPath("legacy")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: path))

        let source = try JSONReevaluationSource(filePath: path)
        #expect(try await source.getSequenceWatermarks(for: 0) == nil)

        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.tickHashes == result.recordedStateHashes)
        // Without watermarks the counter is left alone: events differ in sequence only.
        #expect(!result.serverEventMismatches.isEmpty)
        for mismatch in result.serverEventMismatches {
            #expect(mismatch.expected.count == mismatch.actual.count)
            #expect(mismatch.expected.map(\.typeIdentifier) == mismatch.actual.map(\.typeIdentifier))
            #expect(mismatch.expected.map(\.sequence) != mismatch.actual.map(\.sequence))
        }
    }

    // Test 7
    @Test("A too-low watermark never moves the counter back; the extra event is reported")
    func tooLowWatermarkIsNotRewound() async throws {
        // Live (as recorded): the action emitted nothing and the tick handler emitted at 5.
        // Replay: the action emits, taking 5, so the counter (6) is above W2 (5).
        let frame = ReevaluationTickFrame(
            tickId: 0,
            stateHash: nil,
            actions: [recordedAction(sequence: 4, amount: 1, resolvedAtTick: -1)],
            clientEvents: [],
            lifecycleEvents: [],
            serverEvents: [recordedEvent(sequence: 5, tickId: 0, WatermarkTickEvent(tick: 1))],
            sequenceBeforeInputs: 5,
            sequenceBeforeTickHandler: 5
        )
        let path = tempRecordPath("too-low")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try writeRecordFile(metadata: watermarkMetadata(), frames: [frame], to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeWatermarkTestDefinition(),
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        let mismatch = try #require(result.serverEventMismatches.first)
        #expect(result.serverEventMismatches.count == 1)
        #expect(mismatch.tickId == 0)
        #expect(mismatch.actual.map(\.sequence) == [5, 6])
        #expect(mismatch.actual.map(\.typeIdentifier) == [
            eventType(WatermarkActionEvent(amount: 1)),
            eventType(WatermarkTickEvent(tick: 1)),
        ])
    }

    // Test 8
    @Test("Extra replay event in a tick where live emitted nothing: reported with or without watermarks")
    func extraEventInEmptyTick() async throws {
        let definition = makeWatermarkTestDefinition(emitFromTickHandler: false)
        func frame(watermarked: Bool) -> ReevaluationTickFrame {
            ReevaluationTickFrame(
                tickId: 0,
                stateHash: nil,
                actions: [recordedAction(sequence: 0, amount: 1, resolvedAtTick: -1)],
                clientEvents: [],
                lifecycleEvents: [],
                serverEvents: [],
                sequenceBeforeInputs: watermarked ? 1 : nil,
                sequenceBeforeTickHandler: watermarked ? 1 : nil
            )
        }

        let watermarkedPath = tempRecordPath("extra-watermarked")
        let legacyPath = tempRecordPath("extra-legacy")
        defer {
            try? FileManager.default.removeItem(atPath: watermarkedPath)
            try? FileManager.default.removeItem(atPath: legacyPath)
        }
        try writeRecordFile(metadata: watermarkMetadata(), frames: [frame(watermarked: true)], to: watermarkedPath)
        try writeRecordFile(metadata: watermarkMetadata(), frames: [frame(watermarked: false)], to: legacyPath)

        let watermarked = try await ReevaluationEngine.run(
            definition: definition, initialState: WatermarkTestState(), recordFilePath: watermarkedPath
        )
        #expect(watermarked.serverEventMismatches.count == 1)
        #expect(watermarked.serverEventMismatches.first?.expected.isEmpty == true)
        #expect(watermarked.serverEventMismatches.first?.actual.map(\.sequence) == [1])

        // A frame without watermarks (a tickless land's, in every record this build reads) is
        // compared too: every readable record stores a tick's events whenever live emitted any,
        // so an empty list means none were emitted, and an extra event is a content mismatch
        // (#268). Only frames from before server events were recorded skipped empty lists, and
        // those records are no longer read.
        let legacy = try await ReevaluationEngine.run(
            definition: definition, initialState: WatermarkTestState(), recordFilePath: legacyPath
        )
        #expect(legacy.serverEventMismatches.count == 1)
        #expect(legacy.serverEventMismatches.first?.expected.isEmpty == true)
        #expect(legacy.serverEventVerification == .failed(ticks: [0]))
    }

    // Test 9
    @Test("Recording on vs off: same sent event content and order, same action execution ticks")
    func liveBehaviourUnchangedByRecording() async throws {
        func run(recording: Bool) async throws -> (sent: [String], state: WatermarkTestState) {
            let transport = RecordingTransport()
            let keeper = await makeLiveKeeper(
                definition: makeWatermarkTestDefinition(),
                recording: recording,
                transport: transport
            )
            try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
            for tick in 0..<5 {
                for n in 0..<(tick % 2 + 1) {
                    _ = try await keeper.handleActionEnvelope(
                        emitActionEnvelope(tick * 10 + n),
                        playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
                    )
                }
                await keeper.stepTickOnce()
            }
            return (transport.sent, await keeper.currentState())
        }

        let withRecording = try await run(recording: true)
        let withoutRecording = try await run(recording: false)
        #expect(!withRecording.sent.isEmpty)
        #expect(withRecording.sent == withoutRecording.sent)
        #expect(withRecording.state.actionTicks == withoutRecording.state.actionTicks)
        #expect(withRecording.state.total == withoutRecording.state.total)
    }

    // Test 9a
    /// The record's bytes for ticks whose inputs and tick handler both emit: pinned so that a
    /// change to where an event takes its number (#700 K1b-5 plan D15.3, K2 plan §4.4) shows up
    /// as a byte difference, not only as a replay mismatch. Each frame's watermarks sit between
    /// the input handlers' events and the tick handler's.
    @Test("A recorded tick with events from its inputs and its tick handler keeps its frames")
    func recordedTickFramesArePinned() async throws {
        let keeper = await makeLiveKeeper(definition: makeWatermarkTestDefinition())
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        for amount in [1, 2] {
            _ = try await keeper.handleActionEnvelope(
                emitActionEnvelope(amount),
                playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
            )
        }
        await keeper.stepTickOnce()
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) }
        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(3),
            playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")
        )
        await keeper.stepTickOnce()

        let recorder = try #require(await keeper.getReevaluationRecorder())
        // Close the last tick's pending record, so every frame is a written one: the pending
        // copy encodes differently (it keeps `payloadEncoding`), and pinning it would also pin
        // when the last tick is handed off.
        await recorder.endTurn()
        let frames = await recorder.getAllFrames()
        for frame in frames {
            let before = try #require(frame.sequenceBeforeInputs)
            let handler = try #require(frame.sequenceBeforeTickHandler)
            let tickEvent = eventType(WatermarkTickEvent(tick: 0))
            for event in frame.serverEvents {
                if event.typeIdentifier == tickEvent {
                    #expect(event.sequence >= handler, "tick \(frame.tickId): the tick handler's event is above its watermark")
                } else {
                    #expect(event.sequence >= before && event.sequence < handler, "tick \(frame.tickId): an input's event is between the watermarks")
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = String(decoding: try encoder.encode(frames), as: UTF8.self)
        #expect(encoded == Self.pinnedTickFrames)

        // The pinned scenario replays as it ran.
        let path = tempRecordPath("pinned-tick-frames")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await recorder.save(to: path)
        let result = try await ReevaluationEngine.run(
            definition: makeWatermarkTestDefinition(),
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty, "\(result.serverEventMismatches.map(\.tickId))")
        #expect(result.tickHashes == result.recordedStateHashes)
    }

    /// Captured after the record ends, before K1b-5's move (#700); the move must not change it.
    /// Re-captured for the join flow (#954 5c, the measurement host at 0cb47f88): a tick land's join commits at
    /// its own tick, so the first frame is now p1's join tick and p2's join has a frame of its
    /// own before its action; each frame's watermarks still sit between the input handlers'
    /// events and the tick handler's. The test replays this record with no mismatch.
    private static let pinnedTickFrames = #"[{"actions":[],"clientEvents":[],"initialize":{"sequence":0,"serverEvents":[],"stateHash":"5eae8310dd50693b"},"lifecycleEvents":[{"kind":"initialize","metadata":{},"resolvedAtTick":-1,"resolverOutputs":{},"sequence":0,"tickId":0},{"clientID":"c1","isGuest":false,"kind":"join","metadata":{},"playerID":"p1","resolvedAtTick":-1,"resolverOutputs":{},"sequence":1,"sessionID":"s1","tickId":0}],"sequenceBeforeInputs":2,"sequenceBeforeTickHandler":3,"serverEvents":[{"kind":"serverEvent","payload":{"player":"p1"},"sequence":2,"target":{"ids":[],"kind":"all"},"tickId":0,"typeIdentifier":"WatermarkJoin"},{"kind":"serverEvent","payload":{"tick":1},"sequence":3,"target":{"ids":[],"kind":"all"},"tickId":0,"typeIdentifier":"WatermarkTick"}],"stateHash":"349a7178edb50530","tickId":0},{"actions":[{"clientID":"c1","kind":"action","payload":"eyJhbW91bnQiOjF9","playerID":"p1","resolvedAtTick":0,"resolverOutputs":{},"sequence":4,"sessionID":"s1","typeIdentifier":"WatermarkEmitAction"},{"clientID":"c1","kind":"action","payload":"eyJhbW91bnQiOjJ9","playerID":"p1","resolvedAtTick":0,"resolverOutputs":{},"sequence":5,"sessionID":"s1","typeIdentifier":"WatermarkEmitAction"}],"clientEvents":[],"lifecycleEvents":[],"sequenceBeforeInputs":6,"sequenceBeforeTickHandler":8,"serverEvents":[{"kind":"serverEvent","payload":{"amount":1},"sequence":6,"target":{"ids":[],"kind":"all"},"tickId":1,"typeIdentifier":"WatermarkAction"},{"kind":"serverEvent","payload":{"amount":2},"sequence":7,"target":{"ids":[],"kind":"all"},"tickId":1,"typeIdentifier":"WatermarkAction"},{"kind":"serverEvent","payload":{"tick":2},"sequence":8,"target":{"ids":[],"kind":"all"},"tickId":1,"typeIdentifier":"WatermarkTick"}],"stateHash":"4acc4ec44b655abc","tickId":1},{"actions":[],"clientEvents":[],"lifecycleEvents":[{"clientID":"c2","isGuest":false,"kind":"join","metadata":{},"playerID":"p2","resolvedAtTick":1,"resolverOutputs":{},"sequence":9,"sessionID":"s2","tickId":2}],"sequenceBeforeInputs":10,"sequenceBeforeTickHandler":11,"serverEvents":[{"kind":"serverEvent","payload":{"player":"p2"},"sequence":10,"target":{"ids":[],"kind":"all"},"tickId":2,"typeIdentifier":"WatermarkJoin"},{"kind":"serverEvent","payload":{"tick":3},"sequence":11,"target":{"ids":[],"kind":"all"},"tickId":2,"typeIdentifier":"WatermarkTick"}],"stateHash":"83fbc5d753fe4847","tickId":2},{"actions":[{"clientID":"c2","kind":"action","payload":"eyJhbW91bnQiOjN9","playerID":"p2","resolvedAtTick":2,"resolverOutputs":{},"sequence":12,"sessionID":"s2","typeIdentifier":"WatermarkEmitAction"}],"clientEvents":[],"lifecycleEvents":[],"sequenceBeforeInputs":13,"sequenceBeforeTickHandler":14,"serverEvents":[{"kind":"serverEvent","payload":{"amount":3},"sequence":13,"target":{"ids":[],"kind":"all"},"tickId":3,"typeIdentifier":"WatermarkAction"},{"kind":"serverEvent","payload":{"tick":4},"sequence":14,"target":{"ids":[],"kind":"all"},"tickId":3,"typeIdentifier":"WatermarkTick"}],"stateHash":"40be8b4d2aaa9eee","tickId":3}]"#

    // Test 9b
    @Test("An input that arrives while a live tick's record is held, after its watermarks: replay still matches")
    func inputDuringTickSuspensionStillMatches() async throws {
        let definition = makeWatermarkTestDefinition()
        let gate = WatermarkGate()
        let keeper = await makeLiveKeeper(definition: definition, transport: RecordingTransport())
        let path = tempRecordPath("mid-tick-input")
        defer { try? FileManager.default.removeItem(atPath: path) }

        // The join's tick is tick 0 (#954 5c), the tick the test stepped here before.
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }

        // Tick 1's turn is held at its record (after the tick handler and its outputs); an
        // action arrives then.
        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(1),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        await keeper.installHolds { point in
            if point == .turnRecord { await gate.enterAndWait() }
        }
        let suspendedTick = Task { await keeper.stepTickOnce() }
        guard await gate.waitUntilEntered() else { return }
        await keeper.installHolds(nil)
        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(2),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        gate.release()
        await suspendedTick.value
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()

        let recorder = try #require(await keeper.getReevaluationRecorder())
        let frames = await recorder.getAllFrames()
        // The mid-tick action took its number after tick 1's W2, so its number lies between
        // tick 1's watermarks and tick 2's first watermark.
        let tick1 = try #require(frames.first { $0.tickId == 1 })
        let tick2 = try #require(frames.first { $0.tickId == 2 })
        // A keeper without a transport records its payloads as JSON bytes (#700 K1a).
        let actionAmount: (ReevaluationRecordedAction) -> Int? = { record in
            (try? JSONDecoder().decode(WatermarkEmitAction.self, from: record.payload))?.amount
        }
        let midTick = try #require(frames.flatMap(\.actions).first { actionAmount($0) == 2 })
        let tick1W2 = try #require(tick1.sequenceBeforeTickHandler)
        let tick2W1 = try #require(tick2.sequenceBeforeInputs)
        #expect(midTick.sequence > tick1W2)
        #expect(midTick.sequence < tick2W1)
        try await recorder.save(to: path)

        let sink = CollectingSink()
        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: WatermarkTestState(),
            recordFilePath: path,
            sink: sink
        )
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.tickHashes == result.recordedStateHashes)
        let replayed = await sink.events.sorted { $0.sequence < $1.sequence }
        #expect(replayed.map(\.sequence) == serverEvents(in: frames).map(\.sequence))
    }

    // Test 10
    @Test("Tickless land: no watermarks are written")
    func ticklessLandWritesNoWatermarks() async throws {
        let keeper = await makeLiveKeeper(definition: makeTicklessWatermarkDefinition())
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        _ = try await keeper.handleActionEnvelope(
            emitActionEnvelope(5),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        await keeper.stepTickOnce()

        let state = await keeper.currentState()
        #expect(state.total == 5)
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let frames = await recorder.getAllFrames()
        #expect(!frames.isEmpty)
        #expect(frames.allSatisfy { $0.sequenceBeforeInputs == nil && $0.sequenceBeforeTickHandler == nil })
    }

    // Test 11 (pins current behaviour; the live-side OnInitialize gap is tracked in #66)
    @Test("OnInitialize emitting an event: replay runs it before tick 0 and checks it against the initialize record")
    func onInitializeEmitIsVerifiedBeforeTickZero() async throws {
        let definition = makeWatermarkTestDefinition(emitOnInitialize: true, emitFromTickHandler: false)
        let keeper = await makeLiveKeeper(definition: definition)
        let path = tempRecordPath("on-initialize")
        defer { try? FileManager.default.removeItem(atPath: path) }

        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        try await recorder.save(to: path)

        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty, "the event belongs to tick -1, not tick 0")
        #expect(result.initialize == .passed)
        #expect(result.tickHashes == result.recordedStateHashes)
    }

    // MARK: Per-tick verification rule (shared by the engine and the GameDemo runner)

    private static let tickEvent = recordedEvent(sequence: 5, tickId: 0, WatermarkTickEvent(tick: 1))
    private static let renumbered = recordedEvent(sequence: 9, tickId: 0, WatermarkTickEvent(tick: 1))
    private static let otherPayload = recordedEvent(sequence: 5, tickId: 0, WatermarkTickEvent(tick: 2))

    @Test("Verdict: no mismatches passes")
    func verdictEmpty() {
        #expect(ReevaluationEngine.classifyServerEventMismatches([], watermarkedTicks: []) == .passed)
        #expect(ReevaluationEngine.classifyServerEventMismatches([], watermarkedTicks: [0, 1]) == .passed)
    }

    @Test("Verdict: every tick watermarked fails on a sequence-only mismatch")
    func verdictAllWatermarked() {
        let mismatches = [(tickId: Int64(0), expected: [Self.tickEvent], actual: [Self.renumbered])]
        #expect(ReevaluationEngine.classifyServerEventMismatches(mismatches, watermarkedTicks: [0]) == .failed(ticks: [0]))
    }

    @Test("Verdict: no tick watermarked passes sequence-only and fails content mismatches")
    func verdictNoneWatermarked() {
        let sequenceOnly = [(tickId: Int64(0), expected: [Self.tickEvent], actual: [Self.renumbered])]
        #expect(ReevaluationEngine.classifyServerEventMismatches(sequenceOnly, watermarkedTicks: []) == .passedIgnoringSequence(ticks: [0]))

        let content = [(tickId: Int64(0), expected: [Self.tickEvent], actual: [Self.otherPayload])]
        #expect(ReevaluationEngine.classifyServerEventMismatches(content, watermarkedTicks: []) == .failed(ticks: [0]))

        let count = [(tickId: Int64(0), expected: [Self.tickEvent], actual: [ReevaluationRecordedServerEvent]())]
        #expect(ReevaluationEngine.classifyServerEventMismatches(count, watermarkedTicks: []) == .failed(ticks: [0]))
    }

    @Test("Verdict: mixed record decides per tick, so one legacy frame does not disable strict ticks")
    func verdictMixed() {
        let mismatches = [
            (tickId: Int64(3), expected: [Self.tickEvent], actual: [Self.renumbered]),
            (tickId: Int64(7), expected: [Self.tickEvent], actual: [Self.renumbered]),
        ]
        // Tick 3 is legacy (sequence-only is tolerated), tick 7 is watermarked (must match exactly).
        #expect(ReevaluationEngine.classifyServerEventMismatches(mismatches, watermarkedTicks: [7]) == .failed(ticks: [7]))
        #expect(ReevaluationEngine.classifyServerEventMismatches(Array(mismatches.prefix(1)), watermarkedTicks: [7]) == .passedIgnoringSequence(ticks: [3]))
    }

    @Test("Empty record: nothing to compare, verification passes")
    func emptyRecordPasses() async throws {
        let path = tempRecordPath("empty")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try writeRecordFile(metadata: watermarkMetadata(), frames: [], to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeWatermarkTestDefinition(),
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.maxTickId == -1)
        #expect(result.watermarkedTicks.isEmpty)
        #expect(result.serverEventVerification == .passed)
    }

    @Test("A frame with only one watermark field counts as watermarked; the missing point is not restored")
    func singleWatermarkField() async throws {
        // Only W1 recorded: replay restores 10 before inputs, the tick handler then takes 11.
        let frame = ReevaluationTickFrame(
            tickId: 0,
            actions: [recordedAction(sequence: 3, amount: 2, resolvedAtTick: -1)],
            clientEvents: [],
            lifecycleEvents: [],
            serverEvents: [
                recordedEvent(sequence: 10, tickId: 0, WatermarkActionEvent(amount: 2)),
                recordedEvent(sequence: 11, tickId: 0, WatermarkTickEvent(tick: 1)),
            ],
            sequenceBeforeInputs: 10,
            sequenceBeforeTickHandler: nil
        )
        #expect(frame.sequenceWatermarks == ReevaluationSequenceWatermarks(beforeInputs: 10, beforeTickHandler: nil))
        let path = tempRecordPath("one-field")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try writeRecordFile(metadata: watermarkMetadata(), frames: [frame], to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeWatermarkTestDefinition(),
            initialState: WatermarkTestState(),
            recordFilePath: path
        )
        #expect(result.watermarkedTicks == [0])
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.serverEventVerification == .passed)
    }
}
