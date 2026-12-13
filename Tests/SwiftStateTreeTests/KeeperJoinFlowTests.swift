// Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift
//
// #954 5b-2b-1: the join as a flow, a live keeper's only join path since #954 5c. The cases were
// written against both paths (plan §7.5, rev 0.5.18); they now pin the flow's answers. Lands are
// tickless unless a case says otherwise: a tick land's join is answered at its commit's input
// turn (§5c, D62).

import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurns
@testable import SwiftStateTree
@testable import SwiftStateTreeTesting

@StateNodeBuilder
struct JoinFlowState: StateNodeProtocol {
    /// "join:<player>:<client>" and "leave:<player>:<client>" in the order the handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct JoinFlowResolverOutput: ResolverOutput {
    let seen: String
}

/// The player IDs each resolver saw, by land ID (Review's Q2 differential).
enum JoinFlowSeen {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [String]] = [:]

    static func note(_ landID: String, _ entry: String) { lock.withLock { seen[landID, default: []].append(entry) } }
    static func take(_ landID: String) -> [String] { lock.withLock { seen.removeValue(forKey: landID) ?? [] } }
}

struct JoinFlowCanJoinResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        JoinFlowSeen.note(ctx.landID, "canJoinResolver:\(ctx.playerID.rawValue)")
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

struct JoinFlowOnJoinResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        JoinFlowSeen.note(ctx.landID, "onJoinResolver:\(ctx.playerID.rawValue)")
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

/// A CanJoin resolver held on its land's gate (Review's c1: a join's exits while it resolves).
enum JoinFlowGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]

    static func gate(_ landID: String) -> TestGate {
        lock.withLock {
            if let gate = gates[landID] { return gate }
            let gate = TestGate()
            gates[landID] = gate
            return gate
        }
    }
}

struct JoinFlowHeldResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        await JoinFlowGates.gate(ctx.landID).arrive()
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

/// A CanJoin resolver held per client: a client whose ID starts with "h" waits on
/// `JoinFlowGates.gate("<land>:<client>")`; others pass.
struct JoinFlowClientHeldResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        if ctx.clientID.rawValue.hasPrefix("h") {
            await JoinFlowGates.gate("\(ctx.landID):\(ctx.clientID.rawValue)").arrive()
        }
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

/// An OnLeave resolver held on `JoinFlowGates.gate("<land>:leave")` (a takeover parked behind
/// the old entry's leave).
struct JoinFlowHeldLeaveResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        await JoinFlowGates.gate("\(ctx.landID):leave").arrive()
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

/// Review's a2: an action whose resolver waits on `JoinFlowGates.gate(gate)`, so its job is in
/// flight when a takeover's L1 cancels the entry's jobs.
@Payload
struct JoinFlowHeldAction: ActionPayload {
    typealias Response = JoinFlowActionAck
    let gate: String
}

@Payload
struct JoinFlowActionAck: ResponsePayload {
    let done: Bool
}

@PlainData
struct JoinFlowActionOutput: ResolverOutput {
    let done: Bool
}

@PlainData
struct JoinFlowActionResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = JoinFlowActionOutput
    let gate: String
    func resolve(_ deps: NoServices) async throws -> JoinFlowActionOutput {
        await JoinFlowGates.gate(gate).arrive()
        return JoinFlowActionOutput(done: true)
    }
}

/// What a land under test declares.
struct JoinFlowLandShape: Sendable {
    var maxPlayers: Int?
    /// CanJoin: nil allows; "deny" denies (#1309: CanJoin allows or denies the requested player);
    /// "oneSeat" denies once the state holds a join (#588: a check on state other inputs change).
    var canJoin: String?
    var canJoinResolver = false
    var onJoinResolver = false
    /// CanJoin's resolver waits on the land's gate (`JoinFlowGates`).
    var heldResolver = false
    /// CanJoin's resolver held per client (`JoinFlowClientHeldResolver`).
    var clientHeldResolver = false
    /// OnFinalize records the log it sees (`JoinFlowFinalizeSeen`, case 5).
    var recordsFinalize = false
    /// OnLeave's resolver waits on `JoinFlowGates.gate("<land>:leave")`.
    var heldLeaveResolver = false
    /// A tick land (its loops off: a case steps its ticks with `stepTicks`).
    var tick = false
}

/// The log each land's OnFinalize saw, by land ID (case 5).
enum JoinFlowFinalizeSeen {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [String]] = [:]
    static func note(_ landID: String, _ log: [String]) { lock.withLock { seen[landID] = log } }
    static func log(_ landID: String) -> [String]? { lock.withLock { seen[landID] } }
}

private func makeJoinFlowDefinition(_ shape: JoinFlowLandShape) -> LandDefinition<JoinFlowState> {
    Land("join-flow-test", using: JoinFlowState.self) {
        AccessControl { config in config.maxPlayers = shape.maxPlayers }
        Rules {
            if shape.clientHeldResolver {
                CanJoin(resolvers: JoinFlowClientHeldResolver.self) { _, session, _, _ in
                    joinFlowDecision(shape, session)
                }
            } else if shape.heldResolver {
                CanJoin(resolvers: JoinFlowHeldResolver.self) { state, session, _, _ in
                    if shape.canJoin == "oneSeat", state.log.contains(where: { $0.hasPrefix("join:") }) { return .deny(reason: "full") }
                    return joinFlowDecision(shape, session)
                }
            } else if shape.canJoinResolver {
                CanJoin(resolvers: JoinFlowCanJoinResolver.self) { _, session, _, _ in
                    joinFlowDecision(shape, session)
                }
            } else if shape.canJoin != nil {
                CanJoin { _, session, _ in joinFlowDecision(shape, session) }
            }
            if shape.onJoinResolver {
                OnJoin(resolvers: JoinFlowOnJoinResolver.self) { state, _, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
                }
            } else {
                OnJoin { state, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
                }
            }
            HandleAction(JoinFlowHeldAction.self).prepare { _, action, _ in JoinFlowActionResolver(gate: action.gate) } validate: { _, _, _, _ in
                Verdict { true }
            } apply: { state, _, _, _, _ in
                state.log.append("action")
                return JoinFlowActionAck(done: true)
            }
            if shape.heldLeaveResolver {
                OnLeave(resolvers: JoinFlowHeldLeaveResolver.self) { state, _, ctx in
                    state.log.append("leave:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
                }
            } else {
                OnLeave { state, ctx in
                    state.log.append("leave:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
                }
            }
        }
        if shape.recordsFinalize {
            Lifetime {
                OnFinalize { state, ctx in
                    JoinFlowFinalizeSeen.note(ctx.landID, state.log)
                }
            }
        }
        if shape.tick {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
    }
}

private func joinFlowDecision(_ shape: JoinFlowLandShape, _ session: PlayerSession) -> JoinDecision {
    shape.canJoin == "deny" ? .deny(reason: "no") : .allow
}

private func makeJoinFlowKeeper(_ shape: JoinFlowLandShape = JoinFlowLandShape()) -> (LandKeeper<JoinFlowState>, String) {
    let landID = "join-flow:\(UUID().uuidString)"
    let keeper = LandKeeper<JoinFlowState>(
        definition: makeJoinFlowDefinition(shape),
        initialState: JoinFlowState(),
        autoStartLoops: false,
        landID: landID
    )
    return (keeper, landID)
}

/// A port whose next admission re-enters the keeper, which the re-entry sentinel refuses (case 2).
private final class JoinFlowReentryTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private weak var reentryKeeper: LandKeeper<JoinFlowState>?
    private weak var failingKeeper: LandKeeper<JoinFlowState>?
    private weak var nestedQueryKeeper: LandKeeper<JoinFlowState>?
    /// What the admission answers.
    var admission: JoinAdmission = .admitted
    private var consumed: [Int64] = []
    /// The joins' consumed notices so far, by sequence (case 6).
    var consumedSequences: [Int64] { lock.withLock { consumed } }
    func noteJoinInputsConsumed(_ results: [JoinInputResult]) { lock.withLock { consumed += results.map(\.sequence) } }
    func armAdmissionReentry(_ keeper: LandKeeper<JoinFlowState>) { lock.withLock { reentryKeeper = keeper } }
    /// The next admission notes a transport failure on `keeper` (its mailbox, no re-entry) after
    /// it admits (case 3).
    func armFailureAfterAdmission(_ keeper: LandKeeper<JoinFlowState>) { lock.withLock { failingKeeper = keeper } }
    /// The next admission refuses a nested query through `keeper`, as an adapter whose own core
    /// is called back from the keeper's step does (#1335 F5-0, plan §3.1 (c)).
    func armNestedQueryRefusal(_ keeper: LandKeeper<JoinFlowState>) { lock.withLock { nestedQueryKeeper = keeper } }
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        if let keeper = lock.withLock({ () -> LandKeeper<JoinFlowState>? in defer { reentryKeeper = nil }; return reentryKeeper }) {
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the admission's re-entry the sentinel refuses
        }
        if let keeper = lock.withLock({ () -> LandKeeper<JoinFlowState>? in defer { nestedQueryKeeper = nil }; return nestedQueryKeeper }) {
            keeper.assumeIsolated { $0.refuseNestedQuery(through: "JoinFlowReentryTransport.nested", closing: self) } // lint-allow: turns-isolated: the in-step refusal under test
        }
        if let keeper = lock.withLock({ () -> LandKeeper<JoinFlowState>? in defer { failingKeeper = nil }; return failingKeeper }) {
            keeper.notePendingFailure(LandFailure(kind: .syncPlan, detail: "join-flow case 3", position: LandFailurePosition(stage: .syncPhase)))
        }
        return InStepJoinAdmission(admission)
    }
    func closeOutputs(for failure: LandFailure) {}
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

private enum JoinFlowOutcome: Equatable {
    case allowed(String)
    case denied(String?)
    case roomIsFull
    case other(String)
}

/// A direct join of `player` from session `client`, through the keeper's admission entry.
private func join(_ keeper: LandKeeper<JoinFlowState>, _ player: String, client: String, device: String? = nil, verified: Bool = true) async -> JoinFlowOutcome {
    do {
        let outcome = try await keeper.joinReportingAdmission(
            session: PlayerSession(playerID: player, deviceID: device, isVerified: verified),
            clientID: ClientID(client),
            sessionID: SessionID(client),
            services: LandServices(),
            admitThroughTransport: false,
            intake: nil,
            attemptEnded: nil,
            inserted: nil
        )
        // A stale refusal (#234) changed nothing; its decision is not the land's answer.
        if outcome.refusedStale { return .other("refusedStale") }
        switch outcome.decision {
        case .allow: return .allowed(player)
        case let .deny(reason): return .denied(reason)
        }
    } catch JoinError.roomIsFull {
        return .roomIsFull
    } catch {
        return .other(String(describing: error))
    }
}

@Suite("The join as a flow (#954 5b-2b-1)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperJoinFlowTests {
    @Test("A fresh join is admitted and runs OnJoin once")
    func freshJoin() async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a"])
        #expect(await keeper.joinFlowRowCountForCase() == 0, "c1: the join's row ends with the join")
    }

    @Test("A denied join answers the reason, inserts nobody and runs no OnJoin")
    func deniedJoin() async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape(canJoin: "deny"))
        #expect(await join(keeper, "p1", client: "a") == .denied("no"))
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0, "c1: a refusal ends the row")
    }

    @Test("A full land refuses with roomIsFull")
    func fullLand() async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape(maxPlayers: 1))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p2", client: "b") == .roomIsFull)
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    @Test("A duplicate login takes over: one leave of the old client, then the new join (Review's a1, a3)")
    func takeover() async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape(maxPlayers: 1))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p1", client: "b") == .allowed("p1"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a", "leave:p1:a", "join:p1:b"])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Review's a3: the takeover starts one leave, and the old session's own disconnect after it
    /// adds none (its entry is the new session's by then).
    @Test("A takeover starts exactly one leave; the old session's disconnect afterwards adds none (Review's a3)")
    func takeoverOneLeave() async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p1", client: "b") == .allowed("p1"))
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a", "leave:p1:a", "join:p1:b"])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// G1 (plan rev 0.5.19): two attempted joins of different players racing the last slot get
    /// exactly one roomIsFull, and neither attempt's record outlives it.
    @Test("Two attempted joins race the last slot: exactly one roomIsFull, and no attempt is left (G1)")
    func attemptedJoinsRaceTheLastSlot() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(maxPlayers: 1, heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let first = Task { await join(keeper, "p1", client: "a") }
        let second = Task { await join(keeper, "p2", client: "b") }
        guard await gate.waitForArrivals(2, within: .seconds(10)) else { Issue.record("both resolvers are held: not reached"); return }
        gate.open()
        let outcomes = [await first.value, await second.value]
        #expect(outcomes.filter { $0 == .roomIsFull }.count == 1, "\(outcomes)")
        #expect(outcomes.filter { if case .allowed = $0 { true } else { false } }.count == 1, "\(outcomes)")
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.testPort.joinHolds().attempts == 0, "an attempt outlived its join")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Review's a2: a takeover's L1 runs in the begin step's intake link, where `callOut` traps
    /// (rule 6). Nothing L1 reaches calls out: `leaveBegin` → `cancelActionJobs` →
    /// `cancelActionJob` (`validateDelivery`, `fillActionSlot`'s inline resume, the job task's
    /// cancel) and `scheduleDestroyIfNeeded` (staged only). This case runs the takeover with the
    /// old session's action job in flight, so the cancel path runs inside the link.
    @Test("A takeover whose old session has an action job in flight cancels it in the intake link without a trap (Review's a2)")
    func takeoverCancelsAnActionJobWithoutATrap() async throws {
        let (keeper, landID) = makeJoinFlowKeeper()
        let gateName = "\(landID):action"
        let gate = JoinFlowGates.gate(gateName)
        defer { gate.open() }
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        let action = Task {
            try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: JoinFlowHeldAction.self), payload: AnyCodable(JoinFlowHeldAction(gate: gateName))),
                playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a")
            )
        }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the action's resolver is held: not reached"); return }
        #expect(await join(keeper, "p1", client: "b") == .allowed("p1"))
        let actionFailed: Bool
        do { _ = try await action.value; actionFailed = false } catch { actionFailed = true }
        #expect(actionFailed, "the old session's action was answered as if its entry were still there")
        gate.open()
        #expect(await keeper.currentState().log == ["join:p1:a", "leave:p1:a", "join:p1:b"])
        #expect(await keeper.playerCount() == 1)
    }

    /// Review's c1: a join cancelled while its resolvers run ends with CancellationError, inserts
    /// nobody, and leaves no row.
    @Test("A join cancelled while its resolvers run: CancellationError, nobody inserted, no row left (Review's c1)")
    func cancelledJoinLeavesNoRow() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let call = Task { await join(keeper, "p1", client: "a") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the resolver is held: not reached"); return }
        call.cancel()
        gate.open()
        #expect(await call.value == .other(String(describing: CancellationError())))
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
        #expect(await keeper.testPort.joinHolds().attempts == 0, "the cancelled attempt outlived it")
    }

    /// F5a (Review on #1362): the land fails while a join's CanJoin resolver is held. The
    /// teardown runs beside the live join instance and never waits on it; the land's end
    /// answers the join (two-phase termination).
    @Test("A land that fails while a join's CanJoin resolver is held drains within its bound, and the join is answered as the land ends")
    func landFailureDuringHeldCanJoinDrains() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let call = Task { await join(keeper, "p1", client: "a") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the resolver is held: not reached"); return }
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "f5a-join", position: LandFailurePosition(stage: .syncPhase)))
        gate.open()
        guard await withinHangBound({ await keeper.waitUntilDrained() }) else { Issue.record("the failed land never drained"); return }
        let answered = EventLog()
        Task { _ = await call.value; answered.append("join") }
        guard await answered.waitFor("join") else { Issue.record("the join was never answered"); return }
        let outcome = await call.value
        #expect(outcome != .allowed("p1"), "a join on a failed land: \(outcome)")
        #expect(await keeper.playerCount() == 0)
    }

    /// #1109 item 3: an unverified join refused at intake (the identity rule, the opt-in off)
    /// takes nothing from the verified attempt in flight for the same player: the refusal
    /// supersedes no instance, and the active attempt joins (the engine's rule: #1182's
    /// `audit20RefusedClaim`).
    @Test("An unverified join refused at intake doesn't supersede the verified attempt in flight for its player (#1109 item 3)")
    func refusedUnverifiedJoinLeavesTheActiveAttempt() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let active = Task { await join(keeper, "p1", client: "a") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the active attempt's resolver is held: not reached"); return }
        #expect(await join(keeper, "p1", client: "b", verified: false) == .other(String(describing: JoinError.alreadyJoined)))
        gate.open()
        #expect(await active.value == .allowed("p1"), "the refused join took the active attempt's place")
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a"])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
        #expect(await keeper.testPort.joinHolds().attempts == 0)
    }

    /// M3 on #1339: the tick-wait count adds a pending leave only when a join is parked on it. A
    /// leave whose OnLeave resolver is held, with no join behind it, is no join waiting for a
    /// tick, so a stepper steps nothing for it.
    @Test("A pending leave with no join parked behind it isn't counted as a join waiting for a tick (M3)")
    func pendingLeaveAloneIsNoJoinAwaitingTick() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldLeaveResolver: true, tick: true))
        let leaveGate = JoinFlowGates.gate("\(landID):leave")
        defer { leaveGate.open() }
        #expect(try await keeper.stepTicks { await join(keeper, "p1", client: "a") } == .allowed("p1"))
        let leave = Task { try? await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a")) } // keeper-entry: allow the row holds the keeper's own leave in its OnLeave resolver (M3)
        guard await leaveGate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the OnLeave resolver is held: not reached"); return }
        #expect(await keeper.leavesInFlightForTesting()[PlayerID("p1")] != nil, "the leave is in flight")
        #expect(!(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: .milliseconds(300))), "a leave in its resolver counted as a join waiting for a tick")
        // Past its resolver the leave is a pending item awaiting its tick (Review on #1339):
        // still no join behind it, so still no join waiting for a tick.
        leaveGate.open()
        guard await valueWithinHangBound(leave) != nil else { Issue.record("the leave never returned"); return }
        #expect(!(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: .milliseconds(300))), "a pending leave alone counted as a join waiting for a tick")
        await keeper.forceShutdown()
    }

    /// A stop while a takeover is parked behind the old entry's leave (moved from the core
    /// differential's row 1976, `stopWhileTheRejoinWaits`, #954 F2): the drain's start answers the parked join
    /// `landShuttingDown` and frees what it held, the stop returns once the leave's resolver
    /// ends, and that leave's OnLeave is dropped by the drain.
    @Test("A stop while a takeover waits for the old entry's leave: the join gets landShuttingDown, holds nothing, and the leave's OnLeave is dropped (#954 F2)", arguments: [false, true])
    func stopWhileATakeoverWaits(tick: Bool) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldLeaveResolver: true, tick: tick))
        let leaveGate = JoinFlowGates.gate("\(landID):leave")
        defer { leaveGate.open() }
        let first = try await keeper.stepTicks { await join(keeper, "p1", client: "a") }
        #expect(first == .allowed("p1"))
        let takeover = Task { await join(keeper, "p1", client: "b") }
        guard await leaveGate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the old entry's OnLeave resolver is held: not reached"); return }
        await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1)
        #expect(await keeper.leavesInFlightForTesting()[PlayerID("p1")] != nil, "the old entry's leave is in flight")
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1, "the takeover is parked at its gate, on the leave's end")

        let stop = Task { await keeper.forceShutdown() }
        // Answered at the drain's start, before the leave's resolver ends.
        guard let answer = await valueWithinHangBound(takeover) else { Issue.record("the parked takeover was never answered"); return }
        #expect(answer == .other(String(describing: JoinError.landShuttingDown)))
        let holds = await keeper.testPort.joinHolds()
        #expect(holds.reservations == 0 && holds.attempts == 0, "the parked join's holds outlived it: \(holds)")
        #expect(await keeper.testPort.joinHolds().attempts == 0)
        leaveGate.open()
        await stop.value
        #expect(await keeper.currentState().log == ["join:p1:a"], "the leave's OnLeave was dropped by the drain, and the takeover inserted nobody")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// #588: CanJoin decides in the turn that applies the join, against the state then. Two
    /// joins whose CanJoin resolvers both ran before either applied, on a land with one seat
    /// that CanJoin checks in state and OnJoin takes: one joins, the other is denied.
    @Test("Two joins racing a seat that CanJoin checks in state and OnJoin takes: one joins, one is denied (#588)", arguments: [false, true])
    func canJoinReadsTheStateItsJoinAppliesTo(tick: Bool) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(canJoin: "oneSeat", heldResolver: true, tick: tick))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let outcomes = try await keeper.stepTicks(until: { // keeper-entry: allow the two joins race inside the keeper's own stepper (#588)
            async let first = join(keeper, "p1", client: "a")
            async let second = join(keeper, "p2", client: "b")
            guard await gate.waitForArrivals(2, within: .seconds(10)) else { gate.open(); return [await first, await second] }
            gate.open()
            return [await first, await second]
        }, within: .seconds(30))
        #expect(outcomes.filter { if case .allowed = $0 { true } else { false } }.count == 1, "\(outcomes)")
        #expect(outcomes.filter { $0 == .denied("full") }.count == 1, "\(outcomes)")
        #expect(await keeper.playerCount() == 1)
        let log = await keeper.currentState().log
        #expect(log.count == 1, "\(log)")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Review's S4 on #1339: a second login of the player while the first join's input turn
    /// waits for its commit tick (no entry yet, the first attempt in flight). The newer login
    /// supersedes the older one: the first is answered `superseded`, the second joins, OnJoin
    /// runs once (the second's), and no reservation or attempt is left.
    @Test("A second login while the first join waits for its commit tick supersedes it: one OnJoin, the newer session's")
    func secondLoginWhileTheFirstWaitsForItsTick() async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape(tick: true))
        let first = Task { await join(keeper, "p1", client: "a") }
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: .seconds(10)), "the first join never waited for its tick")
        // The second's intake supersedes the first and answers it, with no tick: awaited
        // before any tick is stepped, so the second can't become a takeover of a committed join.
        let second = Task { await join(keeper, "p1", client: "b") }
        let firstOutcome = await first.value
        let secondOutcome = try await keeper.stepTicks(until: { await second.value }, within: .seconds(30)) // keeper-entry: allow the row orders a supersede before the keeper's own stepper (S4)
        #expect([firstOutcome, secondOutcome] == [.other("superseded"), .allowed("p1")])
        #expect(await keeper.currentState().log == ["join:p1:b"])
        #expect(await keeper.playerCount() == 1)
        let holds = await keeper.testPort.joinHolds()
        #expect(holds.reservations == 0 && holds.attempts == 0, "\(holds)")
    }

    /// Review's c1: a drain while a join's resolvers run refuses the join and leaves no row.
    @Test("A drain while a join's resolvers run: the join is refused, nobody inserted, no row left (Review's c1)")
    func drainedJoinLeavesNoRow() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let call = Task { await join(keeper, "p1", client: "a") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the resolver is held: not reached"); return }
        let stop = Task { await keeper.forceShutdown() }
        gate.open()
        await stop.value
        let outcome = await call.value
        #expect(outcome != .allowed("p1"), "a drained join was admitted: \(outcome)")
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Case 2 (plan §7.5): a refused host drain with a second join parked in its resolvers. J1's
    /// admission re-enters the keeper, so its drain is refused and the land fails. J2, parked, is
    /// answered by the land's failure, not by its `onDrain` (`landShuttingDown`), and neither
    /// player is inserted.
    @Test("2: a refused host drain answers a second parked join with the land's failure; its onDrain doesn't run")
    func refusedHostDrainSkipsPeerOnDrain() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(clientHeldResolver: true))
        let gateB = JoinFlowGates.gate("\(landID):hB")
        defer { gateB.open() }
        let port = JoinFlowReentryTransport()
        await keeper.setTransport(port)
        let parked = Task { await join(keeper, "p2", client: "hB") }
        guard await gateB.waitForArrivals(1, within: .seconds(10)) else { Issue.record("J2 is parked in its resolvers: not reached"); return }
        port.armAdmissionReentry(keeper)
        var first = "joined"
        do {
            _ = try await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"),
                services: LandServices(), admitThroughTransport: true
            )
        } catch { first = String(describing: error) }
        #expect(first.contains("landShuttingDown"), "J1: \(first)")
        gateB.open()
        let second = await parked.value
        // J2 is told what main tells a join whose resolvers run when the land fails (F-b, J4).
        #expect(second == .other(String(describing: JoinError.landShuttingDown)), "J2: \(second)")
        // The land's failure ended it, not its `onDrain` body (MF3): no exit is a drain. The exit
        // log is the engine's debug witness, so a release build skips this half.
        #if DEBUG
        let exits = await keeper.testPort.flowExitLog()
        #expect(!exits.contains { $0.hasSuffix(" drain") }, "an onDrain body ran: \(exits)")
        #expect(exits.contains { $0.hasSuffix(" framework(landFailed)") }, "\(exits)")
        #endif
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Case 3 (plan §7.5, amended on #1278 by Review's ruling): on a tickless land, the
    /// admission notes a transport failure after it answers. The flow refuses the join at the
    /// mailbox re-read after the admission (#161), so OnJoin doesn't run, and answers main's
    /// `landClosed` (#162 (6)).
    @Test("3: a tickless join whose admission notes a failure: landClosed, and OnJoin doesn't run (#161)", arguments: [JoinAdmission.admitted, .admittedCompletesInTurn, .notAdmitted])
    func ticklessJoinReportFailureAfterAdmission(_ admission: JoinAdmission) async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        let port = JoinFlowReentryTransport()
        port.admission = admission
        await keeper.setTransport(port)
        port.armFailureAfterAdmission(keeper)
        var outcome: String
        do {
            let answer = try await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"),
                services: LandServices(), admitThroughTransport: true
            )
            outcome = "returned admitted \(answer.admitted)"
        } catch { outcome = "threw \(error)" }
        #expect(await keeper.waitForFailureForTesting(), "the land failed")
        #expect("\(outcome); OnJoin \(await keeper.currentState().log)" == "threw landClosed; OnJoin []")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Case 4 (plan §7.5): a failure posted right after the batch end's mailbox read (the
    /// `flow-reply` probe runs after `answerFlowHandoffs` reads it, before the send). The join
    /// succeeds, answered once, and the failure is applied at the next boundary: the next join's
    /// step settles on it and fails the land in that step (no transport submit is sent), and that
    /// join isn't inserted.
    @Test("4: a failure posted after the batch end's mailbox read: the join succeeds once; the next step applies the failure")
    func postAfterBatchEndReadAppliesAtNextBoundary() async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        let replies = NSLock()
        nonisolated(unsafe) var replyCount = 0
        await keeper.setInTurnProbeForTesting { [weak keeper] probe in
            guard probe.hasPrefix("flow-reply ") else { return }
            let first = replies.withLock { replyCount += 1; return replyCount == 1 }
            if first {
                keeper?.notePendingFailure(LandFailure(kind: .syncPlan, detail: "join-flow case 4", position: LandFailurePosition(stage: .syncPhase)))
            }
        }
        #expect(await join(keeper, "p1", client: "c1") == .allowed("p1"))
        #expect(replies.withLock { replyCount } == 1, "J1 is answered once")
        #expect(await keeper.currentState().log == ["join:p1:c1"])
        #expect(keeper.pendingFailureForTesting?.detail == "join-flow case 4", "the post is in the mailbox, not applied yet")
        // Bounded: without the fail-stop nothing answers J2, and the case fails on this line.
        guard let second = await valueWithinHangBound(Task { await join(keeper, "p2", client: "c2") }) else {
            Issue.record("J2 was never answered: the settling step didn't fail the land")
            return
        }
        #expect(second != .allowed("p2"), "the next step applies the failure first: \(second)")
        // The step that settled on the noted failure fails the land (Review's ruling, fail-stop):
        // no submit is sent, so nothing else can end it.
        guard await keeper.waitForFailureForTesting(hangBound: .seconds(5)) else {
            Issue.record("the settling step didn't fail the land; J2 \(second)")
            return
        }
        // J2's instance had a record, so the settle leaves it awaiting the land's end (MF-3): its
        // reservation and row go at the end step. The failure's own teardown runs it: no
        // shutdown or other outside call is made here.
        let started = await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }
        let drained = started ? await withinHangBound { await keeper.waitUntilDrained() } : false
        let rows = await keeper.joinFlowRowCountForCase()
        #expect(started && drained && rows == 0, "teardown started \(started), drained \(drained), rows \(rows)")
    }

    /// #1335 F5-0 (plan §3.1 (c)): a nested query refused while the keeper's step runs. The step
    /// fails the land on the sentinel's cause, once, and the refusal posts no `landFailure` mail:
    /// the cause has one consumer. A post would leave a failure noted for the next boundary.
    @Test("A nested query refused during a keeper step fails the land once and posts no failure mail")
    func nestedQueryRefusedInStepPostsNoMail() async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        let port = JoinFlowReentryTransport()
        await keeper.setTransport(port)
        port.armNestedQueryRefusal(keeper)
        var outcome = "returned"
        do {
            _ = try await keeper.joinReportingAdmission( // keeper-entry: allow the admission's in-step refusal needs the raw join with admitThroughTransport
                session: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"),
                services: LandServices(), admitThroughTransport: true
            )
        } catch { outcome = String(describing: error) }
        #expect(outcome != "returned", "the join that refused re-entry was answered as joined")
        #expect(await keeper.waitForFailureForTesting(), "the land failed")
        #expect(keeper.failure?.kind == .keeperReentry, "\(String(describing: keeper.failure))")
        #expect(await keeper.reentryViolationsForTesting == 1, "one re-entry counted")
        #expect(keeper.pendingFailureForTesting == nil, "the in-step refusal posted mail: \(String(describing: keeper.pendingFailureForTesting))")
        await keeper.waitUntilDrained()
    }

    /// Case 5 (plan §7.5): a re-entering admission. The join is refused, OnJoin
    /// doesn't run, and the finalizer sees no OnJoin write.
    @Test("5: a re-entering admission: OnJoin doesn't run, and the finalizer sees no OnJoin write")
    func refusedAdmissionFinalizerSeesOnJoinState() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(recordsFinalize: true))
        let port = JoinFlowReentryTransport()
        await keeper.setTransport(port)
        port.armAdmissionReentry(keeper)
        var outcome = "returned"
        do {
            _ = try await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"),
                services: LandServices(), admitThroughTransport: true
            )
        } catch { outcome = String(describing: error) }
        #expect(outcome.contains("landShuttingDown"), "\(outcome)")
        #expect(await keeper.waitForFailureForTesting(), "the land failed")
        await keeper.forceShutdown()
        #expect(JoinFlowFinalizeSeen.log(landID) == [], "the finalizer saw \(String(describing: JoinFlowFinalizeSeen.log(landID)))")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Review's Q2, closed by #1309 (decision q954ctx): CanJoin's and OnJoin's resolvers see the
    /// requested player (the flow runs them once, merged).
    @Test("Q2: CanJoin's and OnJoin's resolvers see the requested player (#1309)")
    func resolversSeeTheRequestedPlayer() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(canJoinResolver: true, onJoinResolver: true))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await keeper.currentState().log == ["join:p1:a"])
        #expect(JoinFlowSeen.take(landID).sorted() == ["canJoinResolver:p1", "onJoinResolver:p1"])
    }
}

@Payload
struct JoinFlowNumberAction: ActionPayload {
    typealias Response = JoinFlowNumberAck
    let n: Int
}

@Payload
struct JoinFlowNumberAck: ResponsePayload {
    let n: Int
}

@Payload
struct JoinFlowNumberEvent: ServerEventPayload {
    let n: Int
}

/// Case 12 (#954 5b-2b, Review on #1278): a tickless land without OnJoin, recording. A join, then
/// three actions that each emit: the record's sequences, by kind.
private func recordedSequencesWithoutOnJoin() async throws -> [String] {
    let definition = Land("join-flow-no-onjoin", using: JoinFlowState.self) {
        ServerEvents { Register(JoinFlowNumberEvent.self) }
        Rules {
            HandleAction(JoinFlowNumberAction.self) { state, action, ctx in
                state.log.append("action:\(action.n)")
                ctx.emitEvent(JoinFlowNumberEvent(n: action.n), to: .all)
                return JoinFlowNumberAck(n: action.n)
            }
        }
    }
    let landID = "join-flow-no-onjoin:\(UUID().uuidString)"
    let land = try await KeeperTestHarness(definition, initialState: JoinFlowState(), landID: landID, recording: true)
    let keeper = land.keeper
    let recorder = try #require(await keeper.getReevaluationRecorder())
    try await land.join("p1", client: "s1")
    for n in 1...3 {
        _ = try await land.send(JoinFlowNumberAction(n: n), from: "p1", client: "s1")
    }
    try await land.finish()
    await keeper.waitForRecorderSubmissionsForTesting()
    let frames = await recorder.getAllFrames()
    let entries = frames.flatMap { frame in
        frame.lifecycleEvents.map { "lifecycle:\($0.sequence)" } + frame.actions.map { "action:\($0.sequence)" }
            + frame.serverEvents.map { "event:\($0.sequence)" }
    }
    await keeper.forceShutdown()
    return entries.sorted()
}

extension KeeperJoinFlowTests {
    @Test("Case 12: a land without OnJoin records the join without a number")
    func noOnJoinRecordsTheSameSequences() async throws {
        let recorded = try await recordedSequencesWithoutOnJoin()
        #expect(recorded == ["action:0", "action:2", "action:4", "event:1", "event:3", "event:5"])
    }
}

/// A tick land without OnJoin, with the number action (case 12's order cases). Its CanJoin reads
/// the state in the join's input turn: p2 is allowed only after action 1 applied, every other
/// player only before it, so a join's place among the tick's items shows in its answer.
/// The player a harness join was allowed as, nil when denied.
private func makeNoOnJoinTickDefinition() -> LandDefinition<JoinFlowState> {
    Land("join-flow-no-onjoin-tick", using: JoinFlowState.self) {
        ServerEvents { Register(JoinFlowNumberEvent.self) }
        Rules {
            CanJoin { state, session, _ in
                let afterAction = state.log.contains("action:1")
                return (session.playerID == "p2") == afterAction ? .allow : .deny(reason: "out of order")
            }
            HandleAction(JoinFlowNumberAction.self) { state, action, _ in
                state.log.append("action:\(action.n)")
                return JoinFlowNumberAck(n: action.n)
            }
        }
        Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
    }
}

/// The case-12 tick land, driven through the keeper's harness: a join begun
/// there has reached the keeper once the next settle returns, so two begins with a settle
/// between them arrive in that order.
private func makeNoOnJoinTickHarness() async throws -> KeeperTestHarness<JoinFlowState> {
    try await KeeperTestHarness(makeNoOnJoinTickDefinition(), initialState: JoinFlowState(),
                                landID: "join-flow-no-onjoin-tick:\(UUID().uuidString)")
}

extension KeeperJoinFlowTests {
    /// Review on #1278 (3): unnumbered join items keep append order among a tick's items. p1's
    /// join, an action, then p2's join, all appended before one tick. The land's CanJoin reads
    /// the state in the join's input turn and admits p1 only before action 1 and p2 only after
    /// it, so both are admitted only in that order.
    /// Case 12's tickless half is `noOnJoinRecordsTheSameSequences`.
    @Test("Case 12: two joins without OnJoin, appended around an action in one tick, step in append order")
    func unnumberedJoinsStepInAppendOrder() async throws {
        let land = try await makeNoOnJoinTickHarness()
        #expect(try await land.join("p0", client: "c0") == .allow)
        let ticksBefore = land.ticksStepped
        let p1 = land.begin(join: "p1", client: "c1", verified: true)
        guard case .settled = await land.settle() else { Issue.record("not settled after p1's begin"); return }
        _ = try await land.send(JoinFlowNumberAction(n: 1), from: "p0", client: "c0")
        let p2 = land.begin(join: "p2", client: "c2", verified: true)
        guard case .settled = await land.settle() else { Issue.record("not settled after p2's begin"); return }
        let queued = await land.keeper.pendingItemsForTesting().map { item -> String in
            if case let .flowInputTurn(flow) = item { return flow.numbered ? "join:numbered" : "join" }
            return "input"
        }
        #expect(queued == ["join", "input", "join"], "the tick's items, in append order")
        #expect(try await land.reply(of: p1) == .allow, "p1's join ran after the action")
        #expect(try await land.reply(of: p2) == .allow, "p2's join ran before the action")
        #expect(land.ticksStepped == ticksBefore + 1, "one tick stepped all three")
        #expect(try await land.state.log == ["action:1"])
        try await land.finish()
    }

    /// Review on #1278 (3): the drain's drop step takes an unnumbered item by its identity and
    /// answers its caller `landClosed`.
    @Test("Case 12: a drain with an unnumbered join pending drops it and answers landClosed")
    func drainDropsAnUnnumberedJoin() async throws {
        let land = try await makeNoOnJoinTickHarness()
        let pending = land.begin(join: "p1", client: "c1", verified: true)
        guard case .settled = await land.settle() else { Issue.record("not settled after the begin"); return }
        #expect(await land.keeper.pendingItemsForTesting().count == 1)
        await land.keeper.forceShutdown()
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.reply(of: pending) }
        #expect(await land.keeper.pendingItemsForTesting().isEmpty)
    }
}

extension LandKeeper {
    /// The join flow's rows in the keeper's flow reads (Review's c1): 0 on a keeper with no core.
    func joinFlowRowCountForCase() async -> Int {
        liveTurns?.keeperBehavior.flowReads?.joinRowCount ?? 0
    }
}

/// The task's value once it ends, or nil when it doesn't end within the hang bound (as
/// `JoinReplacedDuringOnJoinTests`' helper): a mutant fails on the expectation that reads it,
/// not on the suite's time limit.
private func valueWithinHangBound<T: Sendable>(_ task: Task<T, Never>) async -> T? {
    let ended = EventLog()
    Task {
        _ = await task.value
        ended.append("ended")
    }
    guard await ended.waitFor("ended") else { return nil }
    return await task.value
}

/// #1278 F-b (Review's (2)): the keeper's land-end table, one row per place, each against the
/// answer main gives a join there. A link index alone isn't the place: the resolve link is
/// first at its worker (main: J4, `landShuttingDown`), then at its pending input turn (main's
/// pending-input drop, `LandInputRejection.landClosed`, or by cause on a failed tick land).
extension KeeperJoinFlowTests {
    @Test("F-b: the join's land-end answers by place (link and phase), tick and tickless", arguments: [false, true])
    func landEndAnswersByPlace(tick: Bool) async throws {
        let keeper = LandKeeper<JoinFlowState>(
            definition: tick ? makeNoOnJoinTickDefinition() : makeJoinFlowDefinition(JoinFlowLandShape()),
            initialState: JoinFlowState(), autoStartLoops: false, landID: "join-flow-fb:\(UUID().uuidString)"
        )
        let port = keeper.testPort
        func answer(_ failed: Bool, _ label: String?, _ phase: FlowPlace.Phase) -> String {
            port.joinLandEndAnswer(failed: failed, at: label, phase).map { "\(type(of: $0)).\($0)" } ?? "passed through"
        }
        let shuttingDown = "JoinError.landShuttingDown"
        // Resolvers in flight, either cause.
        #expect(answer(true, "resolve", .worker) == shuttingDown)
        #expect(answer(false, "resolve", .worker) == shuttingDown)
        // A takeover wait (W5 #943, J2c's kick), and the other links.
        for label in ["intake", "takeover"] {
            #expect(answer(true, label, .wait) == shuttingDown, "\(label)")
        }
        // No place: a begin on a land that already ended (`ensureInitialized`).
        #expect(answer(true, nil, .running) == shuttingDown)
        #expect(answer(false, nil, .running) == shuttingDown)
        // The pending input turn: dropped as the land closes (main's `dropPendingInputs`,
        // LandKeeper.swift:5858-5866; case 12) on any land; on a failed land by cause (case 3):
        // tickless `landClosed` (MF-4's dropped input), tick `landShuttingDown`.
        for label in ["resolve", "commit"] {
            #expect(answer(false, label, .pendingInputTurn) == "LandInputRejection.landClosed", "\(label)")
            #expect(answer(true, label, .pendingInputTurn) == (tick ? shuttingDown : "LandInputRejection.landClosed"), "\(label)")
        }
    }
}

/// Rows of the B3-3d plan's keeper credits (#546, PR 1a; plan
/// `Notes/plans/2026-12-13-b3-3d-one-join-chain.md` §R5.3, §R6.1, §R6.9): a cancelled caller's
/// void wakes the join parked on its player's leave, and a destroyed keeper is released.
/// These are pins on today's wake (a `Task` that sends `.joinCallerCancelled`); PR 1a moves the
/// wake to the keeper's standing void credit and keeps them green.
@Suite("The keeper's void wake and credits (#546 B3-3d PR 1a)", .timeLimit(.minutes(2)))
struct KeeperVoidWakeRowsTests {
    /// v6 (§R5.3, §R6.9): a takeover parked on the old entry's leave, its caller cancelled. The
    /// void alone ends the parked join's instance: no tick, input or leave end carries it. The
    /// caller gets `CancellationError`, the join holds nothing, and the old entry stays.
    @Test("v6: a cancelled takeover parked on the leave is answered by its void alone", arguments: [false, true])
    func cancelledParkedTakeoverIsAnsweredByItsVoid(tick: Bool) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldLeaveResolver: true, tick: tick))
        let leaveGate = JoinFlowGates.gate("\(landID):leave")
        defer { leaveGate.open() }
        let first = try await keeper.stepTicks { await join(keeper, "p1", client: "a") }
        #expect(first == .allowed("p1"))
        let takeover = Task { await join(keeper, "p1", client: "b") }
        guard await leaveGate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the old entry's OnLeave resolver: not reached"); return }
        await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1)
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1, "the takeover is parked on the leave's end")
        takeover.cancel()
        guard let answer = await valueWithinHangBound(takeover) else { Issue.record("the cancelled parked takeover was never answered"); return }
        #expect(answer == .other(String(describing: CancellationError())), "\(answer)")
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0, "the parked join's wait outlived it")
        let holds = await keeper.testPort.joinHolds()
        #expect(holds.reservations == 0 && holds.attempts == 0, "the cancelled join's holds outlived it: \(holds)")
        leaveGate.open()
    }

    /// r25 (§R6.1): a destroyed land's keeper is released. PR 1a stores the keeper's own credits
    /// on it, each holding the keeper; the retirement in `drainFinished`/`drainEnded` breaks that
    /// cycle, and without it this row goes red (M-R6.1).
    @Test("r25: a destroyed land releases its keeper", arguments: [false, true])
    func destroyedLandReleasesItsKeeper(tick: Bool) async throws {
        weak var weakKeeper: LandKeeper<JoinFlowState>?
        weak var weakCore: LiveLandTurns?
        do {
            let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape(tick: tick))
            let first = try await keeper.stepTicks { await join(keeper, "p1", client: "a") }
            #expect(first == .allowed("p1"))
            await keeper.forceShutdown()
            await keeper.waitUntilDrained()
            await keeper.waitForDrainTaskForTesting()
            weakKeeper = keeper
            weakCore = keeper.liveTurns
            #expect(weakCore != nil, "control: a live keeper runs on its core")
        }
        // A credit's wake holds the core (D0), and the core's behavior would hold the credits.
        var released = false
        for _ in 0..<10_000 {
            if weakKeeper == nil && weakCore == nil { released = true; break }
            await Task.yield() // wall-clock: a weak reference has no event to wait on; the bound is a yield count (#1466 d13c)
        }
        #expect(released, "the destroyed land's keeper or core is still held: keeper \(weakKeeper == nil ? "released" : "held"), core \(weakCore == nil ? "released" : "held")")
    }
}
