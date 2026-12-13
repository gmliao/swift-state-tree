// Tests/SwiftStateTreeTransportTests/SyncStreamProducerTests.swift
//
// Record format 2.1, live side: the sync outputs and markers the adapter records while in-turn
// sync is on, and that nothing is recorded (or computed) otherwise.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct SyncStreamTestState: StateNodeProtocol {
    @Sync(.broadcast) var ticks: Int = 0
    init() {}
}

@Payload
struct SyncStreamTestEvent: ServerEventPayload {
    let message: String
    init(message: String) {
        self.message = message
    }
}

/// Each tick increments `ticks`, emits one event to everyone and requests a sync.
private func makeSyncStreamLand() -> LandDefinition<SyncStreamTestState> {
    Land("sync-stream-test", using: SyncStreamTestState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
        ServerEvents { Register(SyncStreamTestEvent.self) }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.emitEvent(SyncStreamTestEvent(message: "tick-\(state.ticks)"), to: .all)
                ctx.requestSyncNow()
            }
        }
    }
}

private let syncStreamPathHashes: [String: UInt32] = ["ticks": DeterministicHash.fnv1a32("ticks")]

private actor SyncStreamTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {}
}

private struct SyncStreamFixture<S: StateNodeProtocol> {
    let keeper: LandKeeper<S>
    let adapter: TransportAdapter
    let session = SessionID("sst-session")
    let client = ClientID("sst-client")
    let player = PlayerID("sst-player")
    /// The tick IDs of the ticks the test stepped (`tick`). On the join flow a tick land's join
    /// commits at a tick of its own (#954 5c), so tests name ticks by their place among their own
    /// steps (`tickID(_:)`) or as the last committed one (`lastTickID()`).
    let testTicks = TestTickLog()

    static func make(
        encoding: InTurnEncoding, recording: Bool = true, syncSequence: Bool = false,
        coreClock: any TurnClock = SystemTurnClock()
    ) async -> SyncStreamFixture<SyncStreamTestState> {
        await SyncStreamFixture<SyncStreamTestState>.make(
            definition: makeSyncStreamLand(),
            initialState: SyncStreamTestState(),
            encoding: encoding,
            pathHashes: syncStreamPathHashes,
            recording: recording,
            syncSequence: syncSequence,
            coreClock: coreClock
        )
    }

    /// With `encoder`, the adapter encodes json through it (it ignores `encoding`).
    static func make(
        definition: LandDefinition<S>,
        initialState: S,
        encoding: InTurnEncoding,
        pathHashes: [String: UInt32],
        encoder: (any StateUpdateEncoder)? = nil,
        recording: Bool = true,
        syncSequence: Bool = false,
        coreClock: any TurnClock = SystemTurnClock()
    ) async -> SyncStreamFixture<S> {
        let keeper = LandKeeper<S>(
            definition: definition,
            initialState: initialState,
            enableLiveStateHashRecording: recording,
            autoStartLoops: false
        )
        let transport = SyncStreamTransport()
        let adapter: TransportAdapter
        if let encoder {
            adapter = TransportAdapter(
                keeper: keeper,
                transport: transport,
                landID: "sync-stream-test",
                stateUpdateEncoder: encoder,
                joinsThroughRouter: false,
                clock: coreClock
            )
        } else {
            adapter = TransportAdapter(
                keeper: keeper,
                transport: transport,
                landID: "sync-stream-test",
                encodingConfig: encoding.config.withSyncSequence(syncSequence),
                pathHashes: encoding == .json ? nil : pathHashes,
                joinsThroughRouter: false,
                clock: coreClock
            )
        }
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        return SyncStreamFixture<S>(keeper: keeper, adapter: adapter)
    }

    func join() async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: session, clientID: client, playerID: player)
    }

    func tick() async {
        testTicks.append(await keeper.debugLastCommittedTickId() + 1)
        await keeper.stepTickOnce()
        await adapter.waitForOutboundIdleForTesting()
    }

    /// The tick ID of the test's `index`-th own tick (from 0).
    func tickID(_ index: Int) -> Int64 { testTicks.ids[index] }

    /// The last committed tick's ID, -1 before any.
    func lastTickID() async -> Int64 { await keeper.debugLastCommittedTickId() }

    /// The recorded sync stream, after every submission so far.
    func stream() async throws -> [ReevaluationSyncStreamEntry] {
        await keeper.waitForRecorderSubmissionsForTesting()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        return ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames())
    }
}

/// The stream's entries in order: an output as `<turnKind>@<observedTickId>`, a marker as its kind.
/// The in-turn join records two outputs of its own before its seed (#1333): its tick's, which
/// computes and hashes the broadcast diff with no recipient in scope yet, and its flip's sync-only
/// turn's. Replay reproduces both, so rows pin the whole sequence instead of counting around them.
private func streamShape(_ stream: [ReevaluationSyncStreamEntry]) -> [String] {
    stream.map {
        switch $0 {
        case .output(let output): return "\(output.turnKind.rawValue)@\(output.observedTickId.map(String.init) ?? "-")"
        case .marker(let marker): return marker.kind.rawValue
        }
    }
}

private func outputs(_ stream: [ReevaluationSyncStreamEntry]) -> [ReevaluationRecordedSyncOutput] {
    stream.compactMap { if case .output(let output) = $0 { return output } else { return nil } }
}

private func markers(_ stream: [ReevaluationSyncStreamEntry]) -> [ReevaluationRecordedSyncMarker] {
    stream.compactMap { if case .marker(let marker) = $0 { return marker } else { return nil } }
}

private func ticksPatch(_ value: Int) -> UInt64 {
    CanonicalPatchList([StatePatch(path: "/ticks", operation: .set(.int(value)))]).hash
}

@Suite("Sync stream producer (record format 2.1)", .timeLimit(.minutes(1)))
struct SyncStreamProducerTests {
    @Test("A join records a seed, each tick turn an output with the broadcast diff's hash", arguments: InTurnEncoding.allCases)
    func seedThenTickOutputs(encoding: InTurnEncoding) async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: encoding)
        try await f.join()
        await f.tick()
        await f.tick()
        let stream = try await f.stream()
        #expect(stream.map(\.streamIndex) == Array(0 ..< UInt64(stream.count)), "contiguous, in stream order")
        let joinTick = f.tickID(0) - 1
        #expect(streamShape(stream) == ["tick@\(joinTick)", "syncOnly@\(joinTick)", "seed", "tick@\(f.tickID(0))", "tick@\(f.tickID(1))"])

        let seeds = markers(stream)
        #expect(seeds.count == 1)
        let seed = try #require(seeds.first)
        #expect(seed.kind == .seed)
        #expect(seed.playerID == f.player.rawValue)
        #expect(seed.rejoin == false)
        // The firstSync read state before the test's first tick: before tick 0, or on the join
        // flow after the join's own tick.
        let before = Int(f.tickID(0))
        #expect(seed.observedTickId == f.tickID(0) - 1, "the firstSync read state before the test's first tick")
        #expect(seed.viewHash == CanonicalPatchList([StatePatch(path: "/ticks", operation: .set(.int(before)))]).hash)

        // The test's own ticks, after the join's tick pinned above.
        let ticks = Array(outputs(stream).filter { $0.turnKind == .tick }.dropFirst())
        #expect(ticks.map(\.observedTickId) == [f.tickID(0), f.tickID(1)])
        #expect(ticks.map(\.index) == [0, 0])
        #expect(ticks.map(\.broadcastHash) == [ticksPatch(before + 1), ticksPatch(before + 2)])
        #expect(ticks.allSatisfy { $0.extractionDrops.isEmpty && $0.encodeDropScopes.isEmpty })
        // json / opcodeJsonArray send one combined update per player (broadcast included); opcode
        // 107 sends the broadcast in the merged frame, and this land has no per-player field, so
        // its full plans commit an empty per-player scope.
        #expect(ticks.allSatisfy { $0.perPlayerHash != nil })
        if encoding == .messagepack {
            #expect(ticks.allSatisfy { $0.perPlayerHash == CanonicalPatchList.combinedHash([]) })
        } else {
            #expect(ticks.allSatisfy { $0.perPlayerHash != CanonicalPatchList.combinedHash([]) })
        }
        #expect(zip(ticks, ticks.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
        if encoding == .messagepack {
            // Opcode 107 queues events: each tick's output hashes the one event it consumed.
            #expect(ticks.allSatisfy { $0.eventsHash != nil })
            #expect(ticks[0].eventsHash != ticks[1].eventsHash)
        } else {
            #expect(ticks.allSatisfy { $0.eventsHash == nil })
        }
    }

    @Test("The events hash is the consumed events' canonical hash, with the keeper sequence")
    func eventsHashUsesKeeperSequence() async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: .messagepack)
        try await f.join()
        await f.tick()
        let recorder = try #require(await f.keeper.getReevaluationRecorder())
        await f.keeper.waitForRecorderSubmissionsForTesting()
        // The output consumes every event emitted since the previous output. The in-turn join's
        // tick records an output of its own (with its flip's sync-only turn), which consumed that
        // tick's event (#1333), so the test's tick output consumes only its own.
        let frames = await recorder.getAllFrames().filter { $0.tickId <= f.tickID(0) }
        #expect(frames.map { $0.syncOutputs.map(\.turnKind) } == [[.tick, .syncOnly], [.tick]])
        let output = try #require(frames.last?.syncOutputs.first { $0.turnKind == .tick })
        let expected = try frames.suffix(1).map { frame in
            let event = try #require(frame.serverEvents.first)
            return CanonicalSyncEvent(
                sequence: event.sequence,
                type: event.typeIdentifier,
                payload: .object(["message": .string("tick-\(frame.tickId + 1)")])
            )
        }
        #expect(expected.count == 1)
        #expect(output.eventsHash == CanonicalSyncEvent.hash(expected))
    }

    @Test("A newer session of the player records a clear; its seed is a rejoin (newest wins, #92)")
    func supersedeRecordsClear() async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: .json)
        try await f.join()
        await f.tick()
        let newer = SessionID("sst-session-2"), newerClient = ClientID("sst-client-2")
        await f.adapter.onConnect(sessionID: newer, clientID: newerClient)
        // The adapter's in-turn join (#1333): its JoinResponse and firstSync go out at the flip.
        _ = try #require(try await joinSteppingTicksOnTickLand(f.keeper) { try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
            playerSession: PlayerSession(playerID: f.player.rawValue, deviceID: "dev-2", metadata: [:]),
            clientID: newerClient,
            sessionID: newer,
            authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "sync-stream-test")
        ) })
        let found = markers(try await f.stream())
        #expect(found.map(\.kind) == [.seed, .clear, .seed])
        #expect(found.map(\.playerID) == Array(repeating: f.player.rawValue, count: 3))
        #expect(found.map(\.rejoin) == [false, false, true])
    }

    @Test("A disconnect records a clear; the reconnect's seed is a rejoin")
    func clearAndRejoin() async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: .json)
        try await f.join()
        await f.tick()
        await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        try await f.join()
        let found = markers(try await f.stream())
        #expect(found.map(\.kind) == [.seed, .clear, .seed])
        #expect(found.map(\.playerID) == Array(repeating: f.player.rawValue, count: 3))
        #expect(found.map(\.rejoin) == [false, false, true])
        // On the join flow the rejoin commits at a tick of its own, after the test's tick.
        #expect(found.last?.observedTickId == (await f.lastTickID()), "the rejoin read state after the last tick")
    }

    @Test("An in-place resync records a clear, then a seed marked as a rejoin (#332)", arguments: InTurnEncoding.allCases)
    func resyncSeedIsRejoin(encoding: InTurnEncoding) async throws {
        let clock = SyncLagManualClock()
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: encoding, syncSequence: true, coreClock: clock)
        // The lag timer sleeps on this clock: out of the way, so only the test's own syncs plan
        // (an advance past 3 s would wake a 250 ms timer, whose pass races the acks).
        await f.adapter.setSyncLagTimerIntervalForTesting(.seconds(3600))
        try await f.join()
        await f.adapter.onSyncAck(.max >> 1, from: f.session)
        await f.tick()
        // Acks keep coming but never reach the tick's frame: past 3 s the next plan resyncs.
        clock.advance(3.5)
        await f.adapter.onSyncAck(0, from: f.session)
        await f.tick()
        #expect(await f.adapter.syncLagResyncs == 1)
        let found = markers(try await f.stream())
        #expect(found.map(\.kind) == [.seed, .clear, .seed])
        #expect(found.map(\.rejoin) == [false, false, true])
        #expect(found.last?.observedTickId == f.tickID(1), "the resync read state after the test's second tick")
    }

    @Test("A firstSync read after a tick ran since the join is located at that tick")
    func firstSyncLocatedAfterTick() async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: .json)
        // The in-turn join, its flip held: admitted and registered, no firstSync yet. A tick turn
        // runs, then the flip sends the firstSync: its state read and its position come from one
        // keeper job, so the seed names that tick, never -1 (#1333: the builder-less join and
        // `syncStateForNewPlayer` before).
        await f.adapter.onConnect(sessionID: f.session, clientID: f.client)
        await f.adapter.setJoinFlipHeldForTesting(true)
        let registered = TestGate()
        registered.open()
        await f.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await registered.arrive() })
        let adapter = f.adapter, keeper = f.keeper
        let playerSession = PlayerSession(playerID: f.player.rawValue, deviceID: "dev", metadata: [:], isVerified: true)
        let client = f.client, session = f.session
        let join = Task {
            try await adapter.performJoin( // keeper-entry: allow the row's in-turn join
                playerSession: playerSession, clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "sync-stream-test")
            )
        }
        defer { join.cancel() }
        // On a tick land the join itself commits at a tick (#954 5c): the tick run after it is
        // the next one.
        let reached = try await joinSteppingTicksOnTickLand(keeper) {
            await registered.waitForArrivals(1, within: testHangBound)
        }
        try #require(reached, "the join never registered")
        let ticksAtJoin = await f.keeper.currentState().ticks
        await f.keeper.stepTickOnce()
        await f.adapter.setJoinFlipHeldForTesting(false)
        let joined = try #require(try await joinSteppingTicksOnTickLand(keeper) { try await join.value })
        #expect(joined.completedInTurn, "the join took the not-in-turn path")
        let seed = try #require(markers(try await f.stream()).first { $0.kind == .seed })
        #expect(seed.observedTickId == Int64(ticksAtJoin))
        #expect(seed.viewHash == CanonicalPatchList([StatePatch(path: "/ticks", operation: .set(.int(ticksAtJoin + 1)))]).hash)
    }

    @Test("No recorder, no work: in-turn sync without a recorder", arguments: InTurnEncoding.allCases)
    func noRecorderNoWork(encoding: InTurnEncoding) async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: encoding, recording: false)
        try await f.join()
        await f.tick()
        await f.tick()
        #expect(await f.keeper.getReevaluationRecorder() == nil)
        #expect(await f.keeper.syncStreamCounterForTesting() == 0)
        #expect(await f.adapter.syncOutputDigestCountForTesting == 0)
    }
}

// MARK: - Drops, legacy cycles and stream order

/// A value whose snapshot conversion throws while `broken` is set (an extraction drop).
@PlainData
struct SyncStreamFragile: Codable, Sendable, Equatable, SnapshotValueConvertible {
    var broken: Bool = false
    func toSnapshotValue() throws -> SnapshotValue {
        if broken { throw SyncStreamFault() }
        return .int(0)
    }
}

struct SyncStreamFault: Error {}

@StateNodeBuilder
struct SyncStreamDropState: StateNodeProtocol {
    @Sync(.broadcast) var ticks: Int = 0
    @Sync(.broadcast) var fragile: SyncStreamFragile = SyncStreamFragile()
    @Sync(.perPlayerSlice()) var speeds: [PlayerID: Double] = [:]
    init() {}
}

/// "break" / "fix": broadcast `fragile`; "inf": the caller's `speeds` entry is infinity (json
/// cannot encode it); "speed": the caller's entry is `value`.
@Payload
struct SyncStreamSetAction: ActionPayload {
    typealias Response = SyncStreamSetResponse
    let field: String
    let value: Int
}

@Payload
struct SyncStreamSetResponse: ResponsePayload {
    let ok: Bool
}

private func makeSyncStreamDropLand() -> LandDefinition<SyncStreamDropState> {
    Land("sync-stream-drop-test", using: SyncStreamDropState.self) {
        ServerEvents { Register(SyncStreamTestEvent.self) }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.requestSyncNow()
            }
        }
        Rules {
            HandleAction(SyncStreamSetAction.self) { state, action, ctx in
                switch action.field {
                case "break": state.fragile.broken = true
                case "fix": state.fragile.broken = false
                case "inf": state.speeds[ctx.playerID] = .infinity
                default: state.speeds[ctx.playerID] = Double(action.value)
                }
                return SyncStreamSetResponse(ok: true)
            }
        }
    }
}

private let syncStreamDropPathHashes: [String: UInt32] = Dictionary(
    uniqueKeysWithValues: ["ticks", "fragile", "speeds"].map { ($0, DeterministicHash.fnv1a32($0)) }
)

/// A switch the tests flip from outside the adapter.
private final class SyncStreamSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func set(_ value: Bool) { lock.lock(); on = value; lock.unlock() }
}

/// JSON, except that every per-player update fails while `fails` is on (even an empty one).
private struct SyncStreamFailingEncoder: StateUpdateEncoderWithScope {
    let inner = JSONStateUpdateEncoder()
    let fails: SyncStreamSwitch

    var encoding: StateUpdateEncoding { inner.encoding }

    func encode(update: StateUpdate, landID: String, playerID: PlayerID) throws -> Data {
        try encode(update: update, landID: landID, playerID: playerID, playerSlot: nil, scope: .perPlayer)
    }

    func encode(update: StateUpdate, landID: String, playerID: PlayerID, playerSlot: Int32?) throws -> Data {
        try encode(update: update, landID: landID, playerID: playerID, playerSlot: playerSlot, scope: .perPlayer)
    }

    func encode(update: StateUpdate, landID: String, playerID: PlayerID, playerSlot: Int32?, scope: StateUpdateKeyScope) throws -> Data {
        if case .perPlayer = scope, fails.isOn { throw SyncStreamFault() }
        return try inner.encode(update: update, landID: landID, playerID: playerID, playerSlot: playerSlot)
    }
}

extension SyncStreamFixture where S == SyncStreamDropState {
    static func makeDrop(encoder: (any StateUpdateEncoder)? = nil) async -> SyncStreamFixture<SyncStreamDropState> {
        await make(
            definition: makeSyncStreamDropLand(),
            initialState: SyncStreamDropState(),
            encoding: .json,
            pathHashes: syncStreamDropPathHashes,
            encoder: encoder
        )
    }

    func set(_ field: String, _ value: Int = 0) async throws {
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(
                typeIdentifier: String(describing: SyncStreamSetAction.self),
                payload: AnyCodable(SyncStreamSetAction(field: field, value: value))
            ),
            playerID: player,
            clientID: client,
            sessionID: session
        )
    }

    /// Joins and registers the session without the firstSync.
    func joinWithoutFirstSync() async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        _ = try await keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: client,
            sessionID: session,
            services: LandServices()
        )
        await adapter.registerSession(sessionID: session, clientID: client, playerID: player, authInfo: nil)
    }
}

@Suite("Sync stream producer: drops, legacy cycles, order", .timeLimit(.minutes(1)))
struct SyncStreamProducerDropTests {
    enum DropCase: String, CaseIterable, CustomTestStringConvertible {
        /// A broadcast field whose extraction throws (#535 rows 1, 3).
        case extraction
        /// A per-player value that doesn't encode (#535 row 10).
        case encode
        /// A joiner's first view that doesn't encode at all (#535 row 13).
        case firstView
        var testDescription: String { rawValue }
    }

    @Test("A conversion or encode failure ends the land: the failing plan records no output and no seed (#535)", arguments: DropCase.allCases)
    func failingPlanRecordsNothing(drop: DropCase) async throws {
        let fails = SyncStreamSwitch()
        let f = await SyncStreamFixture<SyncStreamDropState>.makeDrop(encoder: SyncStreamFailingEncoder(fails: fails))
        if drop != .firstView {
            try await f.join()
            await f.tick()
        }
        let before = try await f.stream()
        switch drop {
        case .extraction:
            try await f.set("break")
            await f.tick()
        case .encode:
            try await f.set("inf")
            await f.tick()
        case .firstView:
            fails.set(true)
            try? await f.join()
            // The join's own firstSync, or the tick's full view of an unsynced player.
            await f.keeper.stepTickOnce()
        }
        try #require(await f.keeper.waitForFailureForTesting(), "\(drop): the land failed")
        #expect(f.keeper.failure?.kind == (drop == .extraction ? .syncConversion : .syncEncode))
        let after = try await f.stream()
        // The failing plan records nothing. For a first view, the in-turn join's own tick commits
        // its output before the flip's plan fails (#1333); that output is the join's, not the plan's.
        let added = Array(streamShape(after).dropFirst(streamShape(before).count))
        #expect(added == (drop == .firstView ? ["tick@0"] : []), "\(drop): no output of the failing plan: \(streamShape(after))")
        #expect(markers(after).filter { $0.kind == .seed }.count == markers(before).filter { $0.kind == .seed }.count, "\(drop): no seed")
    }

    @Test("An opcode 107 plan that consumes an event without a keeper sequence has no events hash")
    func eventWithoutSequence() async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: .messagepack)
        try await f.join()
        // Queued outside a turn: no keeper sequence.
        await f.adapter.sendEvent(
            AnyServerEvent(SyncStreamTestEvent(message: "outside")),
            to: .all
        )
        await f.tick()
        let stream = try await f.stream()
        #expect(streamShape(stream) == ["tick@0", "syncOnly@0", "seed", "tick@\(f.tickID(0))"])
        let tick = try #require(outputs(stream).last)
        #expect(tick.eventsHash == nil)
        #expect(tick.encodeDropScopes == ["events"])
    }

    @Test("A freeze settle records a sync-only output, located at its tick; stream indices increase across kinds")
    func settleAndStreamOrder() async throws {
        let f = await SyncStreamFixture<SyncStreamTestState>.make(encoding: .json)
        try await f.join()                 // seed
        await f.tick()                     // tick output, observed at the test's first tick
        await f.tick()                     // tick output, observed at its second
        let frozen = try await f.adapter.debugFreeze()  // the settle's sync-only output
        _ = await f.adapter.debugResume(freezeToken: frozen.freezeToken)
        await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)  // clear
        let stream = try await f.stream()
        #expect(stream.map(\.streamIndex) == Array(0 ..< UInt64(stream.count)))
        let kinds: [String] = stream.map {
            switch $0 {
            case .output(let output): return output.turnKind.rawValue
            case .marker(let marker): return marker.kind.rawValue
            }
        }
        // The in-turn join's tick and flip come first (#1333).
        #expect(kinds == ["tick", "syncOnly", "seed", "tick", "tick", "syncOnly", "clear"])
        // Matched by the settle's stream index: the entry after the two test ticks.
        let settle = try #require(outputs(stream).first { $0.streamIndex == 5 })
        #expect(settle.turnKind == .syncOnly)
        #expect(settle.observedTickId == frozen.tickId)
        #expect(settle.observedTickId == f.tickID(1))
        let sequences = stream.map {
            switch $0 {
            case .output(let output): return output.sequence
            case .marker(let marker): return marker.sequence
            }
        }
        #expect(zip(sequences, sequences.dropFirst()).allSatisfy { $0 <= $1 }, "sequences never decrease: \(sequences)")
    }
}

@Suite("Located reads", .timeLimit(.minutes(1)))
struct LocatedReadTests {
    @Test("State and position come from one keeper job, even when a tick turn runs between two reads")
    func locatedReadIsOnePoint() async throws {
        let keeper = LandKeeper<SyncStreamTestState>(
            definition: makeSyncStreamLand(),
            initialState: SyncStreamTestState(),
            autoStartLoops: false
        )
        await keeper.stepTickOnce()
        // Two separate reads with a tick turn between them describe two different points.
        let separateState = await keeper.currentState()
        await keeper.stepTickOnce()
        let separateTick = await keeper.debugLastCommittedTickId()
        #expect(Int64(separateState.ticks) != separateTick + 1, "the separate reads disagree")
        // The located read: the state after tick N has ticks == N + 1.
        let located = await keeper.currentStateLocated()
        #expect(Int64(located.state.ticks) == located.position.observedTickId + 1)
        await keeper.stepTickOnce()
        let next = await keeper.currentStateLocated()
        #expect(Int64(next.state.ticks) == next.position.observedTickId + 1)
        #expect(next.position.observedTickId == located.position.observedTickId + 1)
        #expect(next.position.sequence > located.position.sequence)
    }
}
