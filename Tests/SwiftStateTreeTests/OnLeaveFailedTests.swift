// Tests/SwiftStateTreeTests/OnLeaveFailedTests.swift
//
// #1326: a leave whose OnLeave resolvers fail (a throw, or the resolver deadline) still applies.
// `OnLeaveFailed` runs instead of OnLeave when the land declares it; otherwise OnLeave runs with
// no resolver outputs and `ctx.resolverFailure` set. The leave's reply is success once the leave
// applied (the maintainer's decision (a) on d1326-leave-reply, plan
// `2026-12-12-f4-leave-onto-the-flow.md` §3.1 item 7): every row awaits the leave with `try`, so
// a failed leave that throws fails the row. A stuck resolver waits on a `TestGate`, never on timing.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTreeTesting

@StateNodeBuilder
struct LeaveFailState: StateNodeProtocol {
    /// "join:<player>", "leave:<player>:<output>:<code>" and "failed:<player>:<code>:<description>"
    /// in the order the handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct LeaveFailOutput: ResolverOutput {
    let value: Int
}

private struct LeaveFailProfileError: Error, CustomStringConvertible {
    var description: String { "the profile store refused" }
}

/// What a land's OnLeave resolver does, by land ID: throw, or wait on the gate.
private final class LeaveFailBox: @unchecked Sendable {
    let gate = TestGate()
    private let lock = NSLock()
    private var stuck = false
    private var throwsAfter = false

    var waitsOnGate: Bool { get { lock.withLock { stuck } } set { lock.withLock { stuck = newValue } } }
    /// With `waitsOnGate`: throws once the gate opens, instead of returning.
    var throwsAfterGate: Bool { get { lock.withLock { throwsAfter } } set { lock.withLock { throwsAfter = newValue } } }
}

private enum LeaveFailBoxes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var boxes: [String: LeaveFailBox] = [:]

    static func box(for landID: String) -> LeaveFailBox {
        lock.withLock {
            if let box = boxes[landID] { return box }
            let box = LeaveFailBox()
            boxes[landID] = box
            return box
        }
    }
}

struct LeaveFailResolver: ContextResolver {
    typealias Output = LeaveFailOutput

    static func resolve(ctx: ResolverContext) async throws -> LeaveFailOutput {
        let box = LeaveFailBoxes.box(for: ctx.landID)
        if box.waitsOnGate {
            await box.gate.arrive()
            if box.throwsAfterGate { throw LeaveFailProfileError() }
            return LeaveFailOutput(value: 1)
        }
        throw LeaveFailProfileError()
    }
}

/// A land whose OnLeave resolver fails, with or without `OnLeaveFailed`; tickless unless `tick`.
private func leaveFailDefinition(declaresFailed: Bool, tick: Bool = false) -> LandDefinition<LeaveFailState> {
    Land("leave-fail-test", using: LeaveFailState.self) {
        Rules {
            OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
            OnLeave(resolvers: LeaveFailResolver.self) { state, output, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue):\(output?.value ?? -1):\(ctx.resolverFailure?.code ?? "-")")
            }
            if declaresFailed {
                OnLeaveFailed { state, failure, ctx in
                    state.log.append("failed:\(ctx.playerID.rawValue):\(failure.code):\(failure.description)")
                }
            }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

/// The land through the harness, after p1 joined and left with `metrics`; the leave answers
/// success (decision (a), the file's header).
private func joinedAndLeft(declaresFailed: Bool, metrics: ResolverDeadlineMetrics = ResolverDeadlineMetrics()) async throws -> KeeperTestHarness<LeaveFailState> {
    let land = try await KeeperTestHarness(leaveFailDefinition(declaresFailed: declaresFailed), initialState: LeaveFailState(),
                                           landID: "leave-fail:\(UUID().uuidString)")
    _ = try await land.join("p1", client: "c1")
    try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
        try await land.leave("p1", client: "c1")
    }
    return land
}

/// A raw keeper, for the timeout rows: the harness turns the resolver deadline off, and these
/// rows need it on. p1 joins, then leaves with a 20 ms deadline; the leave answers success.
private func leftPastTheDeadline(declaresFailed: Bool, _ box: (LeaveFailBox) -> Void) async throws -> LandKeeper<LeaveFailState> {
    let landID = "leave-fail:\(UUID().uuidString)"
    box(LeaveFailBoxes.box(for: landID))
    let keeper = LandKeeper<LeaveFailState>( // keeper-entry: allow a timeout row needs the resolver deadline on, and KeeperTestHarness turns deadlines off by design (#1319 gap)
        definition: leaveFailDefinition(declaresFailed: declaresFailed),
        initialState: LeaveFailState(),
        autoStartLoops: false,
        landID: landID
    )
    try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a timeout row needs the resolver deadline on, and KeeperTestHarness turns deadlines off by design (#1319 gap)
    try await ResolverDeadline.$overrideForTesting.withValue(.milliseconds(20)) {
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a timeout row needs the resolver deadline on, and KeeperTestHarness turns deadlines off by design (#1319 gap)
    }
    return keeper
}

/// Records a land where p1 joins and leaves with a failing OnLeave resolver, saves the record
/// and returns its path with the live state's log. A tick land steps one tick to apply the leave.
private func recordedFailedLeave(declaresFailed: Bool, tick: Bool) async throws -> (path: String, log: [String]) {
    let landID = "leave-fail-record:\(UUID().uuidString)"
    let definition = leaveFailDefinition(declaresFailed: declaresFailed, tick: tick)
    let land = try await KeeperTestHarness(definition, initialState: LeaveFailState(), landID: landID, recording: true)
    let recorder = try #require(await land.keeper.getReevaluationRecorder())
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: landID,
        landType: definition.id,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        metadata: [:],
        landDefinitionID: definition.id,
        rngSeed: DeterministicSeed.fromLandID(landID),
        version: ReevaluationRecordVersion.current
    ))
    _ = try await land.join("p1", client: "c1")
    try await land.leave("p1", client: "c1")
    if tick { try await land.advance(ticks: 1) }
    let log = try await land.state.log
    await land.keeper.waitForRecorderSubmissionsForTesting()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("leave-fail-\(UUID().uuidString).sstr").path
    try await recorder.save(to: path)
    return (path, log)
}

@Suite("OnLeaveFailed (#1326)", .timeLimit(.minutes(1)))
struct OnLeaveFailedTests {
    @Test("A throwing OnLeave resolver with OnLeaveFailed declared: OnLeaveFailed runs with code \"threw\" and the error's description, and OnLeave doesn't")
    func throwRunsOnLeaveFailed() async throws {
        let land = try await joinedAndLeft(declaresFailed: true)
        #expect(await land.keeper.playerCount() == 0)
        #expect(try await land.state.log == ["join:p1", "failed:p1:threw:the profile store refused"])
    }

    @Test("A throwing OnLeave resolver without OnLeaveFailed: OnLeave runs with no output and ctx.resolverFailure set")
    func throwRunsOnLeaveWithTheFailure() async throws {
        let land = try await joinedAndLeft(declaresFailed: false)
        #expect(await land.keeper.playerCount() == 0)
        #expect(try await land.state.log == ["join:p1", "leave:p1:-1:threw"])
    }

    @Test("An OnLeave resolver past the deadline is handled as a throw, with code \"timeout\" and the fixed description", arguments: [true, false])
    func timeoutRunsTheFailureHandler(declaresFailed: Bool) async throws {
        var gate: TestGate?
        defer { gate?.open() }
        let keeper = try await leftPastTheDeadline(declaresFailed: declaresFailed) { box in
            box.waitsOnGate = true
            gate = box.gate
        }
        let expected = declaresFailed ? "failed:p1:timeout:the resolver deadline passed" : "leave:p1:-1:timeout"
        #expect(await keeper.currentState().log == ["join:p1", expected])
    }

    @Test("Counters: a failed leave counts in onLeaveResolverFailures, not in onLeaveDropped")
    func aFailedLeaveIsCountedAsAFailureNotADrop() async throws {
        let metrics = ResolverDeadlineMetrics()
        _ = try await joinedAndLeft(declaresFailed: true, metrics: metrics)
        #expect(metrics.snapshot.onLeaveResolverFailures == 1)
        #expect(metrics.snapshot.onLeaveDropped == 0)
    }

    @Test("The record holds the leave's failure, and replay runs the same handler without the resolvers: 0 mismatches", arguments: [false, true], [false, true])
    func replayRunsTheRecordedFailure(declaresFailed: Bool, tick: Bool) async throws {
        let (path, log) = try await recordedFailedLeave(declaresFailed: declaresFailed, tick: tick)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let expected = declaresFailed ? "failed:p1:threw:the profile store refused" : "leave:p1:-1:threw"
        #expect(log == ["join:p1", expected])

        let source = try ReevaluationRecordFile.openSource(filePath: path)
        #expect(try await source.getMetadata().version == "3.8")
        var leaves: [ReevaluationRecordedLifecycleEvent] = []
        for tickId in 0...max(try await source.getMaxTickId(), 0) {
            leaves += try await source.getLifecycleEvents(for: tickId).filter { $0.kind == "leave" }
        }
        #expect(leaves.map(\.resolverFailure) == [ResolverFailure(code: "threw", description: "the profile store refused")])

        let result = try await ReevaluationEngine.run(
            definition: leaveFailDefinition(declaresFailed: declaresFailed, tick: tick),
            initialState: LeaveFailState(),
            recordFilePath: path
        )
        #expect(result.recordedPassMismatches.isEmpty, "\(result.recordedPassMismatches)")
        #expect(result.serverEventMismatches.isEmpty)
        if tick {
            // The hashes cover the state's log: a replay that ran another handler differs.
            #expect(!result.recordedStateHashes.isEmpty)
            #expect(result.tickHashes.filter { result.recordedStateHashes[$0.key] != nil } == result.recordedStateHashes)
        }
    }

    @Test("Reply (decision (a)): a leave whose OnLeave resolver throws or times out answers success, once applied", arguments: [false, true])
    func aFailedLeaveAnswersSuccess(timesOut: Bool) async throws {
        // Both helpers await the leave with `try`: a throw fails here, named.
        if timesOut {
            var gate: TestGate?
            defer { gate?.open() }
            let keeper = try await leftPastTheDeadline(declaresFailed: true) { box in
                box.waitsOnGate = true
                gate = box.gate
            }
            #expect(await keeper.currentState().log == ["join:p1", "failed:p1:timeout:the resolver deadline passed"])
        } else {
            let land = try await joinedAndLeft(declaresFailed: true)
            #expect(try await land.state.log == ["join:p1", "failed:p1:threw:the profile store refused"])
        }
    }

    @Test("Reply (decision (a)): a failed leave on a tickless land answers success once its input turn applied it")
    func aFailedLeaveAnswersSuccessOnATicklessLand() async throws {
        let land = try await KeeperTestHarness(leaveFailDefinition(declaresFailed: true), initialState: LeaveFailState(),
                                               landID: "leave-fail:\(UUID().uuidString)")
        _ = try await land.join("p1", client: "c1")
        // The harness's leave returns the keeper's answer: a throw fails the row.
        try await land.leave("p1", client: "c1")
        #expect(try await land.state.log == ["join:p1", "failed:p1:threw:the profile store refused"], "answered before the item applied")
    }

    @Test("A drain that starts during the failing resolvers still drops the leave: landClosed, no handler, counted in onLeaveDropped only",
          arguments: [KeeperLeavePath.drive, .flow])
    func aDrainDuringTheFailingResolversDropsTheLeave(path: KeeperLeavePath) async throws {
        let landID = "leave-fail:\(UUID().uuidString)"
        let box = LeaveFailBoxes.box(for: landID)
        box.waitsOnGate = true
        box.throwsAfterGate = true
        let drainHold = TestGate()
        defer { box.gate.open(); drainHold.open() }
        // Raw: the harness's leave refuses while a hold is armed, and the drain must start while
        // the resolver is held.
        // On both leave paths (#1335 F4a): the drive drops it at its append's drain check, the
        // leave flow exits at the resolve seam and its release counts the drop.
        let keeper = KeeperLeavePath.$forNewKeepers.withValue(path) {
            LandKeeper<LeaveFailState>( // keeper-entry: allow a drain must start during a held OnLeave resolver, which the harness's leave can't wait through
                definition: leaveFailDefinition(declaresFailed: true), initialState: LeaveFailState(), autoStartLoops: false, landID: landID)
        }
        await keeper.installHolds(holdsDrainStart: true) { point in
            guard point == .drainStart else { return }
            await drainHold.arrive()
        }
        let metrics = ResolverDeadlineMetrics()
        try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a drain must start during a held OnLeave resolver, which the harness's leave can't wait through
        let leaving = Task {
            try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
                try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a drain must start during a held OnLeave resolver, which the harness's leave can't wait through
            }
        }
        guard await box.gate.waitForArrivals(1) else { Issue.record("the OnLeave resolver never started"); return }
        let stopping = Task { await keeper.forceShutdown() }
        guard await drainHold.waitForArrivals(1) else { Issue.record("the drain never started while the resolver was held"); return }
        #expect(keeper.isDraining)
        // The resolver throws now, inside the drain's window.
        box.gate.open()
        guard case let .finished(.success(result)) = await raceDeadline(.seconds(10), { await leaving.result }) else {
            Issue.record("the leave never returned"); return
        }
        guard case let .failure(error) = result, case .landClosed? = error as? LandInputRejection else {
            Issue.record("the dropped leave answered \(result), not landClosed"); return
        }
        #expect(metrics.snapshot.onLeaveDropped == 1, "\(path)")
        #expect(metrics.snapshot.onLeaveResolverFailures == 0, "\(path)")
        #expect(await keeper.currentState().log == ["join:p1"], "a handler ran for a dropped leave (\(path))")
        drainHold.open()
        _ = await raceDeadline(.seconds(10), { await stopping.value })
    }

    @Test("OnLeaveFailed is declared once per land: a second declaration is refused, as OnLeave's is (#796)")
    func onLeaveFailedOncePerLand() {
        let definition = Land("leave-fail-twice", using: LeaveFailState.self) {
            Rules {
                OnLeaveFailed { _, _, _ in }
                OnLeaveFailed { _, _, _ in }
            }
        }
        #expect(definition.duplicateHandlers.contains { $0.kind == "node" && $0.typeName == "OnLeaveFailed" }, "\(definition.duplicateHandlers)")
    }
}
