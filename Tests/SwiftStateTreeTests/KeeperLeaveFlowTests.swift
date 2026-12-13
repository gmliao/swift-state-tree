// Tests/SwiftStateTreeTests/KeeperLeaveFlowTests.swift
//
// #1335 F4a: the keeper's leave as flows, `leave` (a leave call) and `takeoverLeave` (the leave a
// join's intake began), behind `KeeperLeavePath`. Each row runs on both leave paths unless it
// names one: the drive leave runs OnLeave's resolvers as an untracked effect, the flows as a flow
// request. A held resolver waits on a `TestGate`, never on timing.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct LeaveFlowState: StateNodeProtocol {
    /// "join:<player>:<client>", "leave:<player>:<code>" and "failed:<player>:<code>", in the
    /// order the handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct LeaveFlowOutput: ResolverOutput {
    let value: Int
}

private struct LeaveFlowResolverError: Error, CustomStringConvertible {
    var description: String { "the store refused" }
}

/// What a land's OnLeave resolver does, by land ID: it arrives at the gate, then throws or
/// returns once the gate opens.
private final class LeaveFlowBox: @unchecked Sendable {
    let gate = TestGate()
    private let lock = NSLock()
    private var throwing = true

    var throws_: Bool { get { lock.withLock { throwing } } set { lock.withLock { throwing = newValue } } }
}

private enum LeaveFlowBoxes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var boxes: [String: LeaveFlowBox] = [:]

    static func box(for landID: String) -> LeaveFlowBox {
        lock.withLock {
            if let box = boxes[landID] { return box }
            let box = LeaveFlowBox()
            boxes[landID] = box
            return box
        }
    }
}

struct LeaveFlowResolver: ContextResolver {
    typealias Output = LeaveFlowOutput

    static func resolve(ctx: ResolverContext) async throws -> LeaveFlowOutput {
        let box = LeaveFlowBoxes.box(for: ctx.landID)
        await box.gate.arrive()
        if box.throws_ { throw LeaveFlowResolverError() }
        return LeaveFlowOutput(value: 1)
    }
}

/// A land whose OnLeave resolver waits on its box's gate; tickless unless `tick`. With
/// `destroyWhenEmpty`, an empty land drains 1 ms after its last player left.
private func leaveFlowDefinition(tick: Bool, destroyWhenEmpty: Bool = false) -> LandDefinition<LeaveFlowState> {
    Land("leave-flow-test", using: LeaveFlowState.self) {
        Rules {
            OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)") }
            OnLeave(resolvers: LeaveFlowResolver.self) { state, output, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue):\(output?.value ?? -1):\(ctx.resolverFailure?.code ?? "-")")
            }
            OnLeaveFailed { state, failure, ctx in
                state.log.append("failed:\(ctx.playerID.rawValue):\(failure.code)")
            }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        } else if destroyWhenEmpty {
            Lifetime { DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in } }
        }
    }
}

/// A raw keeper on `path`: these rows hold a leave's resolver while the call is in flight, which
/// the harness's awaited leave can't do.
private func makeLeaveFlowKeeper(path: KeeperLeavePath, tick: Bool, destroyWhenEmpty: Bool = false) -> (LandKeeper<LeaveFlowState>, LeaveFlowBox) {
    let landID = "leave-flow:\(UUID().uuidString)"
    let keeper = KeeperLeavePath.$forNewKeepers.withValue(path) {
        LandKeeper<LeaveFlowState>( // keeper-entry: allow a leave's resolver is held while the call is in flight, which the harness's awaited leave can't do
            definition: leaveFlowDefinition(tick: tick, destroyWhenEmpty: destroyWhenEmpty), initialState: LeaveFlowState(), autoStartLoops: false, landID: landID)
    }
    return (keeper, LeaveFlowBoxes.box(for: landID))
}

/// A join, bounded; on a tick land it steps the ticks its commit waits for.
private func join(_ keeper: LandKeeper<LeaveFlowState>, _ player: String, client: String) async throws {
    try await joinSteppingTicksOnTickLand(keeper) {
        try await keeper.join(playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(client)) // keeper-entry: allow a leave's resolver is held while the call is in flight, which the harness's awaited leave can't do
    }
}

private func leave(_ keeper: LandKeeper<LeaveFlowState>, _ player: String, client: String) async throws {
    try await keeper.leave(playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(client)) // keeper-entry: allow a leave's resolver is held while the call is in flight, which the harness's awaited leave can't do
}

@Suite("The keeper's leave as flows (#1335 F4a)", .timeLimit(.minutes(1)))
struct KeeperLeaveFlowTests {
    /// P3 on `leave`: the resolve link's worker catches the resolver's throw and returns it as a
    /// value, the append link appends the leave with its failure, and OnLeaveFailed runs. While
    /// the resolver is held, the flow path has it as a flow request, the drive as an effect.
    @Test("A leave call whose OnLeave resolver throws applies with OnLeaveFailed; on the flow path the held resolver is a flow request",
          arguments: [KeeperLeavePath.drive, .flow], [false, true])
    func leaveCallAppliesItsFailure(path: KeeperLeavePath, tick: Bool) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: tick)
        defer { box.gate.open() }
        let cross = await collectCrossViolations(keeper)
        try await join(keeper, "p1", client: "c1")
        let leaving = Task { try await leave(keeper, "p1", client: "c1") }
        guard await box.gate.waitForArrivals(1) else { Issue.record("the OnLeave resolver never started (\(path))"); return }
        let standing = await keeper.testPort.standing()
        if path == .flow {
            #expect(standing.flowRequestsInFlight == 1 && standing.effectsInFlight == 0, "\(standing)")
        } else {
            #expect(standing.flowRequestsInFlight == 0 && standing.effectsInFlight == 1, "\(standing)")
        }
        box.gate.open()
        guard case let .finished(.success(result)) = await raceDeadline(.seconds(10), { await leaving.result }) else {
            Issue.record("the leave never returned (\(path))"); return
        }
        #expect(throws: Never.self, "a failed leave answers success (\(path))") { try result.get() }
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the tick that applies the leave appended while its resolver was held, a call the harness's awaited leave can't interleave
        #expect(await keeper.currentState().log == ["join:p1:c1", "failed:p1:threw"], "\(path), tick \(tick)")
        #expect(await keeper.playerCount() == 0)
        // X1 at every step end (report-only on the model; checked on the flow path).
        #expect(cross.labels.isEmpty, "\(cross.labels) (\(path))")
    }

    /// P3 on `takeoverLeave`: a verified rejoin takes over p1; the old entry's leave runs its
    /// resolver (held), and the join waits for the leave's end. The old entry's OnLeaveFailed
    /// runs before the new entry's OnJoin.
    @Test("A takeover whose kicked entry's OnLeave resolver throws applies OnLeaveFailed, then the new OnJoin; on the flow path the held resolver is a flow request",
          arguments: [KeeperLeavePath.drive, .flow])
    func takeoverLeaveAppliesItsFailure(path: KeeperLeavePath) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: false)
        defer { box.gate.open() }
        let cross = await collectCrossViolations(keeper)
        try await join(keeper, "p1", client: "c1")
        let joining = Task { try await join(keeper, "p1", client: "c2") }
        guard await box.gate.waitForArrivals(1) else { Issue.record("the kicked entry's OnLeave resolver never started (\(path))"); return }
        let standing = await keeper.testPort.standing()
        if path == .flow {
            #expect(standing.flowRequestsInFlight == 1 && standing.effectsInFlight == 0, "\(standing)")
        } else {
            #expect(standing.flowRequestsInFlight == 0 && standing.effectsInFlight == 1, "\(standing)")
        }
        box.gate.open()
        guard case let .finished(.success(result)) = await raceDeadline(.seconds(10), { await joining.result }) else {
            Issue.record("the takeover join never returned (\(path))"); return
        }
        #expect(throws: Never.self, "the takeover join (\(path))") { try result.get() }
        #expect(await keeper.currentState().log == ["join:p1:c1", "failed:p1:threw", "join:p1:c2"], "\(path)")
        #expect(await keeper.playerCount() == 1)
        #expect(cross.labels.isEmpty, "\(cross.labels) (\(path))")
    }
    /// Pins the drive's count on a failed land (Review's condition 2): the land fails while a
    /// leave's OnLeave resolver is held. The flow path must match what the drive does here.
    @Test("A land that fails during a leave's OnLeave resolvers: the leave answers and counts as the drive does",
          arguments: [KeeperLeavePath.drive, .flow])
    func failedLandDuringTheResolvers(path: KeeperLeavePath) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: false)
        defer { box.gate.open() }
        // The count's TaskLocal covers every call that steps the keeper here: the drive counts
        // in the resolvers' result step, a leave flow in the failure's end walk.
        let metrics = ResolverDeadlineMetrics()
        try await join(keeper, "p1", client: "c1")
        let leaving = Task {
            try await ResolverDeadline.$metricsForTesting.withValue(metrics) { try await leave(keeper, "p1", client: "c1") }
        }
        guard await box.gate.waitForArrivals(1) else { Issue.record("the OnLeave resolver never started (\(path))"); return }
        await ResolverDeadline.$metricsForTesting.withValue(metrics) {
            await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "f4a-failed-land", position: LandFailurePosition(stage: .syncPhase)))
        }
        box.gate.open()
        guard case let .finished(.success(result)) = await raceDeadline(.seconds(10), { await leaving.result }) else {
            Issue.record("the leave never returned (\(path))"); return
        }
        let answer: String
        switch result {
        case .success: answer = "success"
        case let .failure(error): answer = "\(error)"
        }
        #expect(answer == "landClosed", "PIN: \(path) answered \(answer)")
        #expect(metrics.snapshot.onLeaveDropped == 1, "PIN: \(path) counted \(metrics.snapshot.onLeaveDropped)")
        #expect(await keeper.currentState().log == ["join:p1:c1"], "a handler ran on a failed land (\(path))")
    }

    /// The premise a leave flow's release rests on (Review, plan rev 3.1): on a live land, once
    /// the drain flag is set, no player is left and no leave is in flight, so no leave can open a
    /// window under the flag. Checked where the flag is set: the shutdown turn (a stop with a
    /// player present), `failLand` (also while the last player's leave holds its window, #1429),
    /// and the idle drain's start (a stop while the last player's leave holds its window). A teardown that keeps a player, or a drain start that keeps a
    /// window, turns it red.
    @Test("Once the drain flag is set, the land has no players and no leave in flight",
          arguments: [KeeperLeavePath.drive, .flow], ["shutdownTurn", "failLand", "failLandDuringLeave", "idleDrainStart"])
    func drainFlagMeansNoPlayersAndNoLeaves(path: KeeperLeavePath, setBy: String) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: false)
        defer { box.gate.open() }
        try await join(keeper, "p1", client: "c1")
        var leaving: Task<Result<Void, any Error>, Never>?
        switch setBy {
        case "shutdownTurn":
            guard case .finished = await raceDeadline(.seconds(10), { await keeper.forceShutdown() }) else {
                Issue.record("the stop never returned (\(path))"); return
            }
        case "failLand":
            await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "f4a-premise", position: LandFailurePosition(stage: .syncPhase)))
        case "failLandDuringLeave":
            // The last player's leave holds its window, then the land fails (#1429, Review on
            // #1433): `clearForTeardown` keeps the windows, so only `failLand`'s own sweep ends it.
            leaving = Task { await Result { try await leave(keeper, "p1", client: "c1") } }
            guard await box.gate.waitForArrivals(1) else { Issue.record("the OnLeave resolver never started (\(path))"); return }
            let heldWindows = await keeper.leavesInFlightForTesting().count
            #expect(await keeper.playerCount() == 0 && heldWindows == 1,
                    "control: the leave removed the entry and holds its window (\(path))")
            // Read at the failure's drain start, before the drain's end clears the leaves too.
            let drainHold = TestGate()
            defer { drainHold.open() }
            await keeper.installHolds(holdsDrainStart: true) { point in
                guard point == .drainStart else { return }
                await drainHold.arrive()
            }
            await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "1429-leave", position: LandFailurePosition(stage: .syncPhase)))
            guard await drainHold.waitForArrivals(1) else { Issue.record("the failure's drain never started (\(path))"); return }
            let atStart = await keeper.leavesInFlightForTesting()
            #expect(atStart.isEmpty, "failLand left a leave in flight at the drain's start (\(path))")
            drainHold.open()
        default:
            leaving = Task { await Result { try await leave(keeper, "p1", client: "c1") } }
            guard await box.gate.waitForArrivals(1) else { Issue.record("the OnLeave resolver never started (\(path))"); return }
            let heldWindows = await keeper.leavesInFlightForTesting().count
            #expect(await keeper.playerCount() == 0 && heldWindows == 1,
                    "control: the leave removed the entry and holds its window (\(path))")
            // Read at the drain's start, the step that set the flag, not after the stop returns:
            // the drain's end clears the leaves too, which would hide a start that kept one (the
            // cloud's M3 survived the after-the-stop read).
            let drainHold = TestGate()
            defer { drainHold.open() }
            await keeper.installHolds(holdsDrainStart: true) { point in
                guard point == .drainStart else { return }
                await drainHold.arrive()
            }
            let stopping = Task { await keeper.forceShutdown() }
            guard await drainHold.waitForArrivals(1) else { Issue.record("the idle drain never started (\(path))"); return }
            #expect(keeper.isDraining, "control: the idle drain's start set the flag (\(path))")
            let atStart = await keeper.leavesInFlightForTesting()
            #expect(atStart.isEmpty, "idleDrainStart left a leave in flight at the drain's start (\(path))")
            drainHold.open()
            guard case .finished = await raceDeadline(.seconds(10), { await stopping.value }) else {
                Issue.record("the stop never returned (\(path))"); return
            }
        }
        #expect(keeper.isDraining, "control: \(setBy) set the drain flag (\(path))")
        #expect(await keeper.playerCount() == 0, "\(setBy) left a player (\(path))")
        let windows = await keeper.leavesInFlightForTesting()
        #expect(windows.isEmpty, "\(setBy) left a leave in flight (\(path))")
        box.gate.open()
        if let leaving, case .timedOut = await raceDeadline(.seconds(10), { await leaving.value }) {
            Issue.record("the held leave never returned after the drain started (\(path))")
        }
    }

    /// The plan's second drain exit with an ordinary stop (no failure): a leave whose OnLeave
    /// resolvers run when the idle drain starts ends with the drain: its caller gets `landClosed`,
    /// it counts `onLeaveDropped` once, and OnLeave never applies. The drive drops it at its
    /// append's drain check; the flow exits at the resolve seam with `onDrain` and its release
    /// counts the unresolved window.
    @Test("A leave whose OnLeave resolvers run when a stop starts the idle drain answers landClosed and counts once",
          arguments: [KeeperLeavePath.drive, .flow])
    func stopDuringTheResolvers(path: KeeperLeavePath) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: false)
        defer { box.gate.open() }
        let metrics = ResolverDeadlineMetrics()
        try await join(keeper, "p1", client: "c1")
        try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
            let leaving = Task { await Result { try await leave(keeper, "p1", client: "c1") } }
            guard await box.gate.waitForArrivals(1) else { Issue.record("the OnLeave resolver never started (\(path))"); return }
            // The stop runs to its end while the resolver is held: its idle drain starts (the
            // entry is gone), so the resolvers' result arrives on a draining land.
            guard case .finished = await raceDeadline(.seconds(10), { await keeper.forceShutdown() }) else {
                Issue.record("the stop never returned (\(path))"); return
            }
            #expect(keeper.isDraining, "control: the stop started the drain (\(path))")
            box.gate.open()
            guard case let .finished(.success(result)) = await raceDeadline(.seconds(10), { await leaving.value }) else {
                Issue.record("the leave never returned (\(path))"); return
            }
            guard case let .failure(error) = result, case .landClosed? = error as? LandInputRejection else {
                Issue.record("the leave answered \(result), not landClosed (\(path))"); return
            }
        }
        #expect(metrics.snapshot.onLeaveDropped == 1, "counted \(metrics.snapshot.onLeaveDropped) (\(path))")
        #expect(await keeper.currentState().log == ["join:p1:c1"], "OnLeave applied on a draining land (\(path))")
    }

    /// #1414's premise, checked first: a land failure posted while a takeover join's `.join` step
    /// runs (from another thread, as an adapter closing its gate does; here from the step's
    /// probe at the takeover's intake) is taken by that step's flow engine final check, so the
    /// `.join` step then drives the takeovers on a failed land. The row then pins what the
    /// takeover's leave does there: its OnLeave resolver must not run.
    @Test("#1414: a land failure posted during a takeover join's intake: the takeovers are driven on a failed land, and the old entry's OnLeave resolver doesn't run",
          arguments: [KeeperLeavePath.drive, .flow])
    func failureDuringTakeoverIntake(path: KeeperLeavePath) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: false)
        // Open: a resolver that runs counts its arrival and goes on, so the keeper settles.
        box.gate.open()
        try await join(keeper, "p1", client: "c1")
        let probes = LeaveFlowProbes()
        await keeper.setInTurnProbeForTesting { [weak keeper] label in
            probes.append(label)
            if label == "join-takeover-intake" {
                keeper?.notePendingFailure(LandFailure(kind: .syncPlan, detail: "f4a-1414", position: LandFailurePosition(stage: .syncPhase)))
            }
        }
        let metrics = ResolverDeadlineMetrics()
        let joining = Task {
            try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2")) // keeper-entry: allow the takeover join whose intake step posts the failure
            }
        }
        guard case .finished = await raceDeadline(.seconds(10), { await joining.result }) else {
            Issue.record("the takeover join never returned (\(path))"); return
        }
        let settled = await keeper.testPort.settle(within: .seconds(10))
        guard settled == .settled || settled == .ended else {
            Issue.record("the keeper never settled after the takeover (\(path))"); return
        }
        let seen = probes.labels
        // The premise (#1414's one fact): the takeovers were driven after the failure was taken.
        #expect(seen.contains("join-takeovers-driven failed=true"), "premise: \(seen) (\(path))")
        #expect(keeper.failure != nil, "control: the land failed (\(path))")
        #expect(box.gate.arrivalCount == 0, "the old entry's OnLeave resolver ran on a failed land (\(path))")
        // The old entry's leave began and its OnLeave never runs: one drop.
        #expect(metrics.snapshot.onLeaveDropped == 1, "the skipped takeover's leave counted \(metrics.snapshot.onLeaveDropped) (\(path))")
        #expect(await keeper.currentState().log == ["join:p1:c1"], "a handler ran on a failed land (\(path))")
    }

    /// X2's direct check: a join attempt with no join flow instance holding its reservation is
    /// reported, on both leave paths. The step-level rows above assert X2 holds at every step
    /// end through `collectCrossViolations`.
    @Test("X2: a join attempt with no join flow instance holding its reservation is reported", arguments: [KeeperLeavePath.drive, .flow])
    func x2ReportsAnAttemptWithNoHolder(path: KeeperLeavePath) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: false)
        defer { box.gate.open() }
        let twin = await KeeperLeavePath.$forNewKeepers.withValue(path) { await keeper.coreTwinForTesting() }
        var model = twin.model
        #expect(model.crossInvariantViolations(twin.behavior).isEmpty, "control: a fresh model (\(path))")
        model.membership.beginAttempt(41, requested: PlayerID("ghost"), sessionID: SessionID("s-ghost"), holdsPlace: false)
        #expect(model.crossInvariantViolations(twin.behavior) == ["X2: join attempt 41 (ghost) has no join flow instance holding its reservation"], "\(path)")
        model.membership.endAttempt(41)
        #expect(model.crossInvariantViolations(twin.behavior).isEmpty, "\(path)")
    }

    /// X1's direct check (#1382 §6, layer 2): a leave in flight with no owner is reported on the
    /// leave flow path, and an unresolved leave flow's window of that entry owns it. This is the
    /// check of the release's window end, which no reachable state tells apart (the drain mark
    /// leaves no player to leave): a release that kept the window would leave this entry.
    @Test("X1: a leave in flight with no pending input and no leave flow's window is reported; a window owns it")
    func x1ReportsALeaveWithNoOwner() async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: .flow, tick: false)
        defer { box.gate.open() }
        let twin = await KeeperLeavePath.$forNewKeepers.withValue(.flow) { await keeper.coreTwinForTesting() }
        var model = twin.model
        #expect(model.crossInvariantViolations(twin.behavior).isEmpty, "control: a fresh model")
        let ghost = PlayerID("ghost"), entry = Epoch(rawValue: 7)
        model.membership.noteLeaveBegan(ghost, generation: entry)
        #expect(model.crossInvariantViolations(twin.behavior) == ["X1: ghost's leave in flight (entry epoch 7) has no owner: no pending leave input, no leave flow's window"])
        let number = model.membership.takeLeaveFlowNumber()
        model.membership.beginLeaveFlow(number, of: ghost, generation: entry)
        #expect(model.crossInvariantViolations(twin.behavior).isEmpty, "the window owns the leave")
        // The append resolved the window and nothing else owns it: reported again.
        model.membership.resolveLeaveFlow(number)
        #expect(model.crossInvariantViolations(twin.behavior).count == 1)
        // On the drive path the model can't see the running effect that owns it: not checked.
        let (driveKeeper, driveBox) = makeLeaveFlowKeeper(path: .drive, tick: false)
        defer { driveBox.gate.open() }
        let drive = await KeeperLeavePath.$forNewKeepers.withValue(.drive) { await driveKeeper.coreTwinForTesting() }
        var driveModel = drive.model
        driveModel.membership.noteLeaveBegan(ghost, generation: entry)
        #expect(driveModel.crossInvariantViolations(drive.behavior).isEmpty)
    }

    /// The plan's third drain exit (rev 3): a leave whose input waits in the pending inputs when
    /// the land ends is dropped (`dropPendingInputs`), which ends its window and fails its waiter;
    /// it counts `onLeaveDropped` once too, on both paths, so every leave whose OnLeave never runs
    /// is counted. On a tick land the appended leave waits for the next tick; the land fails first.
    @Test("A leave appended on a tick land and dropped by the land's failure before its tick counts onLeaveDropped once",
          arguments: [KeeperLeavePath.drive, .flow])
    func droppedPendingLeaveCounts(path: KeeperLeavePath) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: path, tick: true)
        box.gate.open()
        let metrics = ResolverDeadlineMetrics()
        try await join(keeper, "p1", client: "c1")
        try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
            // A tick land answers the leave at its append; its input waits for the tick.
            try await leave(keeper, "p1", client: "c1")
            await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "f4a-drop", position: LandFailurePosition(stage: .syncPhase)))
        }
        #expect(await keeper.currentState().log == ["join:p1:c1"], "control: the leave's input never applied (\(path))")
        let windows = await keeper.leavesInFlightForTesting()
        #expect(windows.isEmpty, "the drop left the window (\(path))")
        #expect(metrics.snapshot.onLeaveDropped == 1, "the dropped leave counted \(metrics.snapshot.onLeaveDropped) (\(path))")
        // Its resolver threw, but its handler never ran: a drop only (the counters are disjoint).
        #expect(metrics.snapshot.onLeaveResolverFailures == 0, "a dropped failed leave counted as a failure (\(path))")
    }

    /// The release of `leaveWindow`, called directly (Codex on #1422): an unresolved window ends
    /// with its leave in flight and counts one drop; a resolved one (its append ran, so the
    /// pending input owns the leave) is only removed, with no count and the leave left open.
    @Test("The leave window's release: an unresolved window ends its leave and counts a drop; a resolved one counts nothing", arguments: [false, true])
    func releaseOfTheLeaveWindow(resolved: Bool) async throws {
        let (keeper, box) = makeLeaveFlowKeeper(path: .flow, tick: false)
        defer { box.gate.open() }
        let twin = await KeeperLeavePath.$forNewKeepers.withValue(.flow) { await keeper.coreTwinForTesting() }
        var model = twin.model
        let player = PlayerID("p9"), entry = Epoch(rawValue: 3)
        model.membership.noteLeaveBegan(player, generation: entry)
        let number = model.membership.takeLeaveFlowNumber()
        model.membership.beginLeaveFlow(number, of: player, generation: entry)
        if resolved { model.membership.resolveLeaveFlow(number) }
        let metrics = ResolverDeadlineMetrics()
        ResolverDeadline.$metricsForTesting.withValue(metrics) { model.leaveFlowReleaseWindow(number) }
        #expect(model.membership.leaveFlowWindows.isEmpty, "the window outlived its release")
        if resolved {
            #expect(model.membership.leavesInFlight[player] == entry, "the release ended a leave its pending input owns")
            #expect(metrics.snapshot.onLeaveDropped == 0)
        } else {
            #expect(model.membership.leavesInFlight[player] == nil, "the release left the leave in flight")
            #expect(metrics.snapshot.onLeaveDropped == 1)
        }
    }
}

/// The labels a keeper's in-turn probe fired, in order.
private final class LeaveFlowProbes: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func append(_ label: String) { lock.withLock { seen.append(label) } }
    var labels: [String] { lock.withLock { seen } }
}

/// The cross-model violations a keeper's sub-model report carries, step by step.
private final class CrossViolations: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func append(_ more: [String]) { lock.withLock { seen += more } }
    var labels: [String] { lock.withLock { seen } }
}

/// Collects `crossViolations` from every core step of `keeper` from now on.
private func collectCrossViolations(_ keeper: LandKeeper<LeaveFlowState>) async -> CrossViolations {
    let cross = CrossViolations()
    await keeper.testPort.onSubModelReport { report in
        if !report.crossViolations.isEmpty { cross.append(report.crossViolations.map { "\(report.route): \($0)" }) }
    }
    return cross
}


/// A port that logs the keeper's calls on it in order, and can post a failure from its
/// `retireSessionInStep` (an adapter closing its gate there would).
private final class TakeoverRetireTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    /// Called from `retireSessionInStep`, when set.
    var onRetire: (@Sendable () -> Void)?
    var calls: [String] { lock.withLock { log } }
    private func note(_ call: String) { lock.withLock { log.append(call) } }
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func retireSessionInStep(playerID: PlayerID, sessionID: SessionID, entryGeneration: Epoch, joiningSessionID: SessionID, recordsSyncStream: Bool) -> InStepSessionRetirement {
        note("retire:\(sessionID.rawValue)")
        onRetire?()
        return InStepSessionRetirement()
    }
    func closeOutputs(for failure: LandFailure) { note("closeOutputs") }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func landDidFail(_ failure: LandFailure) async { note("landDidFail") }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// The takeover join's driven takeovers on a land a failure applied after #1414's read (#1425
/// M1, Review on #1430): the retirement and the leave each read the failure after a prologue.
@Suite("A takeover on a land failed after the takeovers' read (#1425)", .serialized, .timeLimit(.minutes(1)))
struct TakeoverAfterFailedReadTests {
    private static func takeoverJoin(
        path: KeeperLeavePath, port: TakeoverRetireTransport, post: @escaping @Sendable (LandKeeper<LeaveFlowState>?, String) -> Void
    ) async throws -> (keeper: LandKeeper<LeaveFlowState>, box: LeaveFlowBox, drops: Int) {
        let landID = "leave-flow:\(UUID().uuidString)"
        let keeper = KeeperLeavePath.$forNewKeepers.withValue(path) {
            LandKeeper<LeaveFlowState>(definition: leaveFlowDefinition(tick: false), initialState: LeaveFlowState(), autoStartLoops: false, landID: landID, transport: port) // keeper-entry: allow the row's port logs the retirement's order against the gate close
        }
        let box = LeaveFlowBoxes.box(for: landID)
        box.gate.open()
        try await join(keeper, "p1", client: "c1")
        await keeper.setInTurnProbeForTesting { [weak keeper] label in post(keeper, label) }
        let metrics = ResolverDeadlineMetrics()
        let joining = Task {
            try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2")) // keeper-entry: allow the takeover join
            }
        }
        guard case .finished = await raceDeadline(.seconds(10), { await joining.result }) else {
            Issue.record("the takeover join never returned (\(path))")
            return (keeper, box, metrics.snapshot.onLeaveDropped)
        }
        let settled = await keeper.testPort.settle(within: .seconds(10))
        #expect(settled == .settled || settled == .ended, "the keeper never settled (\(path))")
        return (keeper, box, metrics.snapshot.onLeaveDropped)
    }

    /// A failure posted after the `.join` step's final check, at the takeovers' read: the read
    /// sees none, and the retirement's prologue applies it.
    @Test("a failure posted at the takeovers' read: no retirement, no OnLeave, one drop", arguments: [KeeperLeavePath.drive, .flow])
    func failurePostedAtTheTakeoversRead(path: KeeperLeavePath) async throws {
        let port = TakeoverRetireTransport()
        let run = try await Self.takeoverJoin(path: path, port: port) { keeper, label in
            guard label == "join-takeovers-driven failed=false" else { return }
            keeper?.notePendingFailure(LandFailure(kind: .syncPlan, detail: "at-read", position: LandFailurePosition(stage: .syncPhase)))
        }
        #expect(run.keeper.failure?.detail == "at-read", "control: the land failed (\(path))")
        #expect(!port.calls.contains { $0.hasPrefix("retire:") }, "retired the old session on a failed land: \(port.calls) (\(path))")
        #expect(run.box.gate.arrivalCount == 0, "the old entry's OnLeave resolver ran on a failed land (\(path))")
        #expect(run.drops == 1, "the skipped takeover's leave counted \(run.drops) (\(path))")
        #expect(await run.keeper.currentState().log == ["join:p1:c1"], "a handler ran on a failed land (\(path))")
    }

    /// The retirement's port call posts a failure: the leave after it reads the failure in its
    /// own step's prologue and doesn't start.
    @Test("a failure the retirement posts: the takeover's leave doesn't start, one drop", arguments: [KeeperLeavePath.drive, .flow])
    func failurePostedByTheRetirement(path: KeeperLeavePath) async throws {
        let port = TakeoverRetireTransport()
        let keeperBox = PrologueKeeperBox()
        port.onRetire = { keeperBox.note(LandFailure(kind: .syncPlan, detail: "at-retire", position: LandFailurePosition(stage: .syncPhase))) }
        let run = try await Self.takeoverJoin(path: path, port: port) { keeper, label in
            guard label == "join-takeovers-driven failed=false", let keeper else { return }
            keeperBox.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        }
        #expect(run.keeper.failure?.detail == "at-retire", "control: the land failed (\(path))")
        #expect(port.calls.filter { $0.hasPrefix("retire:") } == ["retire:c1"], "\(port.calls) (\(path))")
        #expect(run.box.gate.arrivalCount == 0, "the old entry's OnLeave resolver ran on a failed land (\(path))")
        #expect(run.drops == 1, "the skipped takeover's leave counted \(run.drops) (\(path))")
        #expect(await run.keeper.currentState().log == ["join:p1:c1"], "a handler ran on a failed land (\(path))")
    }
}
