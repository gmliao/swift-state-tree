// Tests/SwiftStateTreeTests/AsyncResolverConsistencyTests.swift
//
// Deterministic re-evaluation consistency test:
// - Live mode: schedule random joins/leaves/actions over ticks, record, hash per tick
// - Re-evaluation mode: load record, step ticks deterministically, hash per tick, compare

import Foundation
import Testing
@testable import SwiftStateTree
import Logging
import SwiftStateTreeTestSupport

// MARK: - Test State

@StateNodeBuilder
struct AsyncResolverConsistencyTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0

    @Sync(.broadcast)
    var playersJoined: [String: Int] = [:]

    @Sync(.broadcast)
    var counter: Int = 0

    public init() {}
}

// MARK: - Test Actions

@Payload
struct IncrementCounterConsistencyAction: ActionPayload {
    typealias Response = IncrementCounterConsistencyResponse
    let amount: Int
}

@Payload
struct IncrementCounterConsistencyResponse: ResponsePayload {
    let newValue: Int
}

// MARK: - Async Resolver

/// Resolver holds by player ID. Only a row that holds a join registers one, under a player name
/// no other row uses, so the randomized row runs unheld.
private enum ConsistencyResolverHolds {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]
    static func gate(for player: String) -> TestGate? { lock.withLock { gates[player] } }
    static func set(_ gate: TestGate?, for player: String) { lock.withLock { gates[player] = gate } }
}


struct SlowDeterministicConsistencyResolver: ContextResolver {
    typealias Output = SlowDeterministicConsistencyOutput

    static func resolve(ctx: ResolverContext) async throws -> SlowDeterministicConsistencyOutput {
        // A row that holds this player's resolver past the live loop's ticks.
        if let hold = ConsistencyResolverHolds.gate(for: ctx.playerID.rawValue) { await hold.arrive() }
        // Simulate async latency; important: actor yields while sleeping.
        try await Task.sleep(for: .milliseconds(25))

        // Deterministic output (Hashable is NOT deterministic, so use DeterministicHash)
        let stable = DeterministicHash.stableInt32(ctx.playerID.rawValue)
        return SlowDeterministicConsistencyOutput(stableInt: stable)
    }
}

/// The action's form of the same resolver (#769): a value, built with the sender's ID.
@PlainData
struct SlowDeterministicConsistency: Resolver {
    typealias Dependencies = NoServices
    let playerID: PlayerID

    func resolve(_ deps: NoServices) async throws -> SlowDeterministicConsistencyOutput {
        try await Task.sleep(for: .milliseconds(25))
        return SlowDeterministicConsistencyOutput(stableInt: DeterministicHash.stableInt32(playerID.rawValue))
    }
}

@PlainData
struct SlowDeterministicConsistencyOutput: ResolverOutput {
    let stableInt: Int32
}

// MARK: - Test Land Definition

private func createConsistencyTestLandDefinition() -> LandDefinition<AsyncResolverConsistencyTestState> {
    Land("async-resolver-consistency-test", using: AsyncResolverConsistencyTestState.self) {
        Rules {
            OnJoin(resolvers: SlowDeterministicConsistencyResolver.self) { state, slowDeterministicConsistency, ctx in
                state.playersJoined[ctx.playerID.rawValue] = Int((slowDeterministicConsistency as SlowDeterministicConsistencyOutput?)?.stableInt ?? 0)
            }

            OnLeave(resolvers: SlowDeterministicConsistencyResolver.self) { state, _, ctx in
                state.playersJoined.removeValue(forKey: ctx.playerID.rawValue)
            }

            HandleAction(IncrementCounterConsistencyAction.self).prepare { _, _, ctx in
                SlowDeterministicConsistency(playerID: ctx.playerID)
            } apply: { state, action, slowDeterministicConsistency, _ in
                let bias = Int(slowDeterministicConsistency?.stableInt ?? 0) % 7
                state.counter += action.amount + bias
                return IncrementCounterConsistencyResponse(newValue: state.counter)
            }
        }

        Lifetime {
            // Interval won't be used in this test because we run with autoStartLoops:false and manual stepping.
            Tick(every: .seconds(3600)) { state, _ in
                state.ticks += 1
            }
        }
    }
}

// MARK: - Deterministic Hash

private func hashState(_ state: AsyncResolverConsistencyTestState) -> String {
    let syncEngine = SyncEngine(for: AsyncResolverConsistencyTestState.self)
    let snapshot: StateSnapshot
    do {
        snapshot = try syncEngine.snapshot(from: state, mode: .all)
    } catch {
        return "error"
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(snapshot) else {
        return "error"
    }
    return DeterministicHash.toHex64(DeterministicHash.fnv1a64(data))
}

// MARK: - Scheduling

private enum ScheduledOp {
    case join(player: String)
    case leave(player: String)
    case action(player: String, amount: Int)
}

private struct LcgRng {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }
}

private func buildSchedule(seed: UInt64, totalTicks: Int, players: [String]) -> [Int: [ScheduledOp]] {
    var rng = LcgRng(seed: seed)
    var schedule: [Int: [ScheduledOp]] = [:]

    // Join each player at a deterministic random tick in [0, totalTicks/4)
    var joinTickByPlayer: [String: Int] = [:]
    for p in players {
        let t = rng.nextInt(max(1, totalTicks / 4))
        joinTickByPlayer[p] = t
        schedule[t, default: []].append(.join(player: p))
    }

    // Random leaves for half players after they joined
    for p in players.enumerated().compactMap({ idx, p in idx % 2 == 0 ? p : nil }) {
        let joinTick = joinTickByPlayer[p] ?? 0
        let leaveTick = min(totalTicks - 1, joinTick + 5 + rng.nextInt(max(1, totalTicks / 2)))
        schedule[leaveTick, default: []].append(.leave(player: p))
    }

    // Random actions on random ticks after join; avoid acting before join
    let actionCount = totalTicks * 2
    for _ in 0..<actionCount {
        let p = players[rng.nextInt(players.count)]
        let joinTick = joinTickByPlayer[p] ?? 0
        let t = joinTick + 1 + rng.nextInt(max(1, totalTicks - joinTick - 1))
        let amount = 1 + rng.nextInt(5)
        schedule[t, default: []].append(.action(player: p, amount: amount))
    }

    return schedule
}

// MARK: - Test

// The resolvers' sleeps run under no deadline: a starved runner can outlast it, and this test
// isn't about it (#1077).
@Test("Verify deterministic replay consistency with async resolvers and randomized scheduling", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
func testAsyncResolverConsistency() async throws {
    let logger = createColoredLogger(
        loggerIdentifier: "com.swiftstatetree.async-test",
        scope: "AsyncResolverConsistencyTest"
    )

    let totalTicks = 80
    let seed: UInt64 = 0xC0FFEE
    let players = (0..<5).map { "p\($0)" }
    let schedule = buildSchedule(seed: seed, totalTicks: totalTicks, players: players)

    let tempDir = FileManager.default.temporaryDirectory
    let recordingFile = tempDir.appendingPathComponent("async-resolver-test-\(UUID().uuidString).json")

    defer {
        try? FileManager.default.removeItem(at: recordingFile)
    }

    let rejections = RejectionLog()
    let liveHashes = try await runLive(
        totalTicks: totalTicks,
        seed: seed,
        players: players,
        schedule: schedule,
        recordingFile: recordingFile.path,
        rejections: rejections,
        logger: logger
    )

    // A delivery is rejected only when the sender's entry changed during the resolvers. This
    // schedule never re-joins, so only a leave can change an entry: every rejected action must
    // belong to a player with a leave in the schedule. Which of that player's actions are
    // rejected depends on resolver timing, so the exact set isn't asserted.
    var leavingPlayers: Set<String> = []
    var scheduledActions: [String: Int] = [:]
    for op in schedule.values.joined() {
        switch op {
        case .leave(let player): leavingPlayers.insert(player)
        case .action(let player, _): scheduledActions[player, default: 0] += 1
        case .join: break
        }
    }
    let rejected = await rejections.entries
    for player in players {
        let count = rejected.filter { $0.player == player }.count
        if leavingPlayers.contains(player) {
            #expect(count <= scheduledActions[player, default: 0])
        } else {
            #expect(count == 0, "\(player) never leaves, yet \(count) of its actions were rejected")
        }
    }

    // A join throws `.superseded` only when its entry went during its OnJoin resolvers (#860).
    // With no re-join in the schedule, only the player's own leave removes it: every superseded
    // join belongs to a player with a leave in the schedule, the pair is dropped, and the player
    // is absent at the end. Whether a scheduled leave lands inside the 25 ms OnJoin resolvers
    // depends on how fast `stepTickOnce` runs, so which leaving players are superseded isn't
    // asserted (a known limitation: the order is timing, not a hold).
    let supersededJoins = await rejections.supersededJoins
    let finalPlayers = await rejections.finalPlayers
    // Order, not timing: a join can be superseded only by its player's own leave, which was
    // recorded as issued before it reached the keeper.
    let early = await rejections.supersededBeforeTheirLeave
    #expect(early.isEmpty, "joins superseded before their player's leave was sent: \(early)")
    for entry in supersededJoins {
        #expect(leavingPlayers.contains(entry.player), "\(entry.player) never leaves, yet its join at tick \(entry.tick) was superseded")
        #expect(!finalPlayers.contains(entry.player), "\(entry.player)'s join was superseded, yet the player is in the final state")
    }
    #expect(Set(supersededJoins.map(\.player)).count == supersededJoins.count, "a player's join was superseded twice: \(supersededJoins)")
    for player in players where !leavingPlayers.contains(player) {
        #expect(finalPlayers.contains(player), "\(player) never leaves, yet it isn't in the final state")
    }

    let replayHashes = try await runReevaluation(
        recordingFile: recordingFile.path,
        logger: logger
    )

    let maxTickId = max(liveHashes.keys.max() ?? -1, replayHashes.keys.max() ?? -1)
    var mismatches: [(Int64, String, String)] = []
    for tickId in 0...maxTickId {
        let a = liveHashes[tickId] ?? "missing"
        let b = replayHashes[tickId] ?? "missing"
        if a != b {
            mismatches.append((tickId, a, b))
        }
    }

    if !mismatches.isEmpty {
        var message = "Deterministic replay FAILED. Mismatches: \(mismatches.count)\n"
        for (tickId, a, b) in mismatches.prefix(10) {
            message += "  tick \(tickId): live=\(a) replay=\(b)\n"
        }
        struct ConsistencyTestError: Error {
            let message: String
        }
        Issue.record(ConsistencyTestError(message: message))
    }
    
    #expect(mismatches.isEmpty, "All ticks should match between live and replay modes")
}

@Test("A join whose OnJoin resolver outlasts the live loop's ticks is still answered: the wait for the scheduled ops steps the tick its join commits at (#954 5c), instead of parking forever", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
func heldJoinOutlastsTheTickLoop() async throws {
    let player = "held-\(UUID().uuidString)"
    let hold = TestGate()
    ConsistencyResolverHolds.set(hold, for: player)
    defer {
        hold.open()
        ConsistencyResolverHolds.set(nil, for: player)
    }
    let recordingFile = FileManager.default.temporaryDirectory.appendingPathComponent("async-resolver-held-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: recordingFile) }
    let rejections = RejectionLog()
    let logger = createColoredLogger(loggerIdentifier: "com.swiftstatetree.async-test", scope: "AsyncResolverConsistencyTest")
    // The join's resolver is held until every scheduled tick has run, then released.
    let returned = await withinHangBound {
        do {
            _ = try await runLive(
            totalTicks: 2, seed: 1, players: [player], schedule: [0: [.join(player: player)]],
            recordingFile: recordingFile.path, rejections: rejections, logger: logger,
            afterTickLoop: {
                guard await hold.waitForArrivals(1, within: testHangBound) else {
                    Issue.record("the held join's resolver never ran"); return
                }
                hold.open()
            }
        )
        } catch {
            Issue.record("the live run threw: \(error)")
        }
    }
    #expect(returned, "the live run parked on its op tasks: the held join's commit tick never came")
    #expect(await rejections.finalPlayers.contains(player), "the held join isn't in the final state")
}

// MARK: - Helper Functions

/// The actions rejected at delivery in the live run.
private actor RejectionLog {
    struct Entry: Sendable {
        let player: String
        let tick: Int
    }
    private(set) var entries: [Entry] = []
    /// The joins that threw `JoinError.superseded`: the player's leave came during their OnJoin
    /// resolvers.
    private(set) var supersededJoins: [Entry] = []
    /// `playersJoined`'s keys after the live run's last tick.
    private(set) var finalPlayers: Set<String> = []

    func add(player: String, tick: Int) {
        entries.append(Entry(player: player, tick: tick))
    }

    func addSupersededJoin(player: String, tick: Int, leaveIssued: Bool) {
        supersededJoins.append(Entry(player: player, tick: tick))
        if !leaveIssued { supersededBeforeTheirLeave.append(Entry(player: player, tick: tick)) }
    }

    /// The players whose scheduled leave was sent to the keeper, recorded before the call.
    private var leavesIssued: Set<String> = []
    /// Superseded joins whose player's leave hadn't been sent yet: none is justified.
    private(set) var supersededBeforeTheirLeave: [Entry] = []

    func issueLeave(player: String) {
        leavesIssued.insert(player)
    }

    func leaveIssued(_ player: String) -> Bool {
        leavesIssued.contains(player)
    }

    func setFinalPlayers(_ players: Set<String>) {
        finalPlayers = players
    }
}

/// The live run's wait for its ops gave up: thrown, so the test fails where it waited.
private struct LiveRunStalled: Error, CustomStringConvertible {
    let description: String
}

private func runLive(
    totalTicks: Int,
    seed: UInt64,
    players: [String],
    schedule: [Int: [ScheduledOp]],
    recordingFile: String,
    rejections: RejectionLog,
    logger: Logger,
    afterTickLoop: @Sendable () async -> Void = {}
) async throws -> [Int64: String] {
    let definition = createConsistencyTestLandDefinition()
    let keeper = LandKeeper<AsyncResolverConsistencyTestState>(
        definition: definition,
        initialState: AsyncResolverConsistencyTestState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false
    )

    // Set record metadata (required)
    if let recorder = await keeper.getReevaluationRecorder() {
        let meta = ReevaluationRecordMetadata(
            landID: "async-resolver-consistency-test:local",
            landType: "async-resolver-consistency-test",
            createdAt: Date(),
            metadata: [
                "mapId": "test-map",
                "seed": "\(seed)"
            ],
            landDefinitionID: definition.id,
            initialStateHash: nil,
            landConfig: ["autoStartLoops": AnyCodable(false)],
            rngSeed: seed,
            ruleVariantId: nil,
            ruleParams: nil,
            version: "1.0",
            extensions: nil
        )
        await recorder.setMetadata(meta)
    }

    var opTasks: [Task<Void, Error>] = []
    var hashes: [Int64: String] = [:]

    for tick in 0..<totalTicks {
        if let ops = schedule[tick] {
            for op in ops {
                switch op {
                case .join(let player):
                    opTasks.append(Task {
                        do {
                            try await keeper.join(
                                playerID: PlayerID(player),
                                clientID: ClientID("c-\(player)"),
                                sessionID: SessionID("s-\(player)")
                            )
                        } catch JoinError.superseded {
                            // The player's leave came during its OnJoin resolvers: the OnJoin and
                            // the OnLeave are both dropped (#860), and the join says so. The
                            // test checks each one is justified.
                            await rejections.addSupersededJoin(player: player, tick: tick, leaveIssued: await rejections.leaveIssued(player))
                        }
                    })
                case .leave(let player):
                    opTasks.append(Task {
                        // Before the keeper sees the leave: a superseded join must find it.
                        await rejections.issueLeave(player: player)
                        try await keeper.leave(
                            playerID: PlayerID(player),
                            clientID: ClientID("c-\(player)")
                        )
                    })
                case .action(let player, let amount):
                    opTasks.append(Task {
                        let envelope = ActionEnvelope(
                            typeIdentifier: String(describing: IncrementCounterConsistencyAction.self),
                            payload: AnyCodable(IncrementCounterConsistencyAction(amount: amount))
                        )
                        do {
                            _ = try await keeper.handleActionEnvelope(
                                envelope,
                                playerID: PlayerID(player),
                                clientID: ClientID("c-\(player)"),
                                sessionID: SessionID("s-\(player)")
                            )
                        } catch LandInputRejection.senderSuperseded {
                            // The sender's entry changed while the action's resolvers ran: the
                            // action is rejected at delivery and never recorded (a sequence gap
                            // replay must step over). The test checks each one is justified.
                            await rejections.add(player: player, tick: tick)
                        }
                    })
                }
            }
        }

        await keeper.stepTickOnce()
        let state = await keeper.currentState()
        hashes[Int64(tick)] = hashState(state)
    }

    await afterTickLoop()

    // Wait for the ops, stepping ticks at settled points: a tick land's join commits at the
    // land's next tick (#954 5c), so a join whose resolvers outlast the loop above is answered
    // only by a tick stepped here; a bare wait on its task parks forever. Bounded (#614).
    let opsDone = EventLog()
    for t in opTasks {
        Task {
            _ = try? await t.value
            opsDone.append("op")
        }
    }
    let joinsBegun = schedule.values.joined().filter { if case .join = $0 { true } else { false } }.count
    var nextTick = Int64(totalTicks)
    var waitTicks = 0
    while opsDone.events.count < opTasks.count {
        let outcome = await keeper.testPort.settle(joinsBegun: joinsBegun, within: testHangBound)
        guard outcome == .settled else {
            throw LiveRunStalled(description: "the land answered \(outcome) instead of settling; \(opsDone.events.count) of \(opTasks.count) ops done")
        }
        if opsDone.events.count >= opTasks.count { break }
        guard waitTicks < 16 else {
            throw LiveRunStalled(description: "\(opsDone.events.count) of \(opTasks.count) ops done after \(waitTicks) extra ticks")
        }
        await keeper.stepTickOnce() // keeper-entry: allow the live run steps its own ticks, as the loops above and below do
        hashes[nextTick] = hashState(await keeper.currentState())
        nextTick += 1
        waitTicks += 1
    }
    for t in opTasks {
        _ = try await t.value
    }

    // Flush a few more ticks.
    for _ in 0..<10 {
        await keeper.stepTickOnce()
        let tickId = nextTick
        nextTick += 1
        let state = await keeper.currentState()
        hashes[tickId] = hashState(state)
    }

    await rejections.setFinalPlayers(Set(await keeper.currentState().playersJoined.keys))

    guard let recorder = await keeper.getReevaluationRecorder() else {
        throw NSError(domain: "AsyncResolverConsistencyTest", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "ReevaluationRecorder not available"
        ])
    }
    try await recorder.save(to: recordingFile)
    logger.info("Recording saved", metadata: ["file": .string(recordingFile)])

    return hashes
}

private func runReevaluation(
    recordingFile: String,
    logger: Logger
) async throws -> [Int64: String] {
    let definition = createConsistencyTestLandDefinition()
    let source = try ReevaluationRecordFile.openSource(filePath: recordingFile)
    let maxTickId = try await source.getMaxTickId()

    let keeper = LandKeeper<AsyncResolverConsistencyTestState>(
        reevaluating: definition,
        initialState: AsyncResolverConsistencyTestState(),
        source: source)

    var hashes: [Int64: String] = [:]
    for tickId in 0...maxTickId {
        await keeper.stepTickOnce()
        let state = await keeper.currentState()
        hashes[tickId] = hashState(state)
    }

    logger.info("Re-evaluation completed", metadata: [
        "maxTickId": .stringConvertible(maxTickId)
    ])
    return hashes
}
