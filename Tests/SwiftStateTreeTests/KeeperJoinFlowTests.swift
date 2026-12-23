// Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift
//
// #954 5b-2b-1: the join as a flow, a live keeper's only join path since #954 5c. The cases were
// written against both paths (plan §7.5, rev 0.5.18); they now pin the flow's answers. Lands are
// tickless unless a case says otherwise: a tick land's join is answered at its commit's input
// turn (§5c, D62).

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTurns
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
private final class JoinFlowReentryTransport: KeeperAttachedPort, @unchecked Sendable {
    private let lock = NSLock()
    private weak var reentryKeeper: LandKeeper<JoinFlowState>?
    private weak var failingKeeper: LandKeeper<JoinFlowState>?
    private weak var nestedQueryKeeper: LandKeeper<JoinFlowState>?
    /// The attachment the keeper handed this port (#1522), presented by its nested refusal as
    /// the adapter's is: the attached port refuses.
    private var attachment: KeeperAttachment?
    func keeperAttached(_ attachment: KeeperAttachment) { lock.withLock { self.attachment = attachment } }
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
            let attachment = lock.withLock { self.attachment }
            keeper.assumeIsolated { $0.refuseNestedQuery(through: "JoinFlowReentryTransport.nested", closing: self, attachment: attachment) } // lint-allow: turns-isolated: the in-step refusal under test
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

@Suite("The join as a flow (#954 5b-2b-1)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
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
    @Test("A join cancelled while its resolvers run: CancellationError, nobody inserted, no row left (Review's c1)", .callsOnly("the caller's cancel exists only on the call; by mail, AttemptEndByMailTests \"k4: an end voids a join in its resolvers, and the keeper then settles\""))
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

    /// #1355 M3: the keeper's own late-result path. A second login supersedes a join whose
    /// resolver is held: the first instance ends and its worker's request moves to
    /// `flows.retiring` while the worker is still out. The worker's result then reaches the
    /// keeper as a late result, and `handleLateResult` retires the request through
    /// `flowRouteLate`. A keeper that drops that call leaves the request in `flows.retiring`.
    /// The resolver deadline is off, so the held resolver keeps the worker out past the supersede.
    /// A cancelled join is no such case: with the deadline armed its worker returns at the cancel,
    /// and with it off the join isn't answered until the worker returns, so no request is retired
    /// ahead of its worker (the first design of this row passed under the mutant). The settle
    /// waits for the late result to be applied: no timing orders it.
    @Test("A join superseded while its worker is out: the worker's late result leaves flows.retiring empty and lateUnmatched at 0 (#1355 M3)")
    func lateResultOfASupersededJoinRetiresItsRequest() async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldResolver: true))
        await keeper.testPort.attach(KeeperHarnessSeams(resolverDeadlinesOff: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let first = Task { await join(keeper, "p1", client: "a") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the first resolver is held: not reached"); return }
        let second = Task { await join(keeper, "p1", client: "b") }
        // The supersede answers the first join while its worker is still out.
        guard case .finished(.success(let firstOutcome)) = await raceDeadline(.seconds(10), { await first.value }) else {
            Issue.record("the superseded join was never answered while its worker is held")
            return
        }
        #expect(firstOutcome == .other("superseded"))
        let before = await keeper.testPort.flowLateTables()
        try #require(before.retiring == 1, "the superseded join's request isn't waiting for its worker: \(before)")
        gate.open()
        guard case .finished(.success(let secondOutcome)) = await raceDeadline(.seconds(10), { await second.value }) else {
            Issue.record("the second join never completed")
            return
        }
        #expect(secondOutcome == .allowed("p1"))
        // The settle holds while the closed request's worker is still out (#1538): the late result
        // is applied in the worker's own return segment, not as mail.
        let outcome = await keeper.testPort.settle(within: .seconds(10))
        try #require(outcome == .settled, "the late result never retired the closed request: \(outcome)")
        let tables = await keeper.testPort.flowLateTables()
        #expect(tables.retiring == 0, "the late result left \(tables.retiring) closed request(s) in flows.retiring")
        #expect(tables.lateUnmatched == 0, "a matched late result was counted unmatched: \(tables.lateUnmatched)")
    }

    /// #1538: a settle doesn't return while a retired request's worker is still out and not parked
    /// (the supersede moved its request to `flows.retiring`; the worker's late result isn't mail).
    /// The event is the settle's own registration: a settle that answers at once registers no
    /// waiter, so the hook never fires and the row names the gap at its bound.
    @Test("A settle waits while a superseded join's worker is still out, and returns once its late result is applied (#1538)")
    func settleWaitsForARetiredWorker() async throws {
        // Client "hA" is held per client; client "c2" passes, so the second join finishes and
        // only the retired request's worker is out when the settle runs.
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(clientHeldResolver: true))
        await keeper.testPort.attach(KeeperHarnessSeams(resolverDeadlinesOff: true))
        let gate = JoinFlowGates.gate("\(landID):hA")
        defer { gate.open() }
        let first = Task { await join(keeper, "p1", client: "hA") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the first resolver is held: not reached"); return }
        guard case .finished(.success(.allowed("p1"))) = await raceDeadline(.seconds(10), { await join(keeper, "p1", client: "c2") }) else {
            Issue.record("the second join never completed while the first worker is held")
            return
        }
        guard case .finished(.success(.other("superseded"))) = await raceDeadline(.seconds(10), { await first.value }) else {
            Issue.record("the superseded join was never answered while its worker is held")
            return
        }
        try #require(await keeper.testPort.flowLateTables().retiring == 1, "the superseded join's request isn't waiting for its worker")
        #expect(await keeper.testPort.standing().flowRequestsRetiring == 1, "the standing doesn't report the retiring request")
        // The held worker is out and not parked, and nothing else is in flight: a settle that
        // counts it registers a waiter and doesn't answer.
        let registered = EventLog()
        await keeper.testPort.onSettleWaitParked { registered.append("registered") }
        let settle = Task { await keeper.testPort.settle(within: .seconds(10)) }
        let waited = await registered.waitFor("registered")
        gate.open()
        let outcome = await settle.value
        await keeper.testPort.onSettleWaitParked(nil)
        #expect(waited, "the settle answered while a retired worker was still out")
        #expect(outcome == .settled, "the late result's end didn't wake the settle: \(outcome)")
        #expect(await keeper.testPort.flowLateTables().retiring == 0)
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
        let error = await joinFailure {
            _ = try await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"),
                services: LandServices(), admitThroughTransport: true
            )
        }
        #expect(await keeper.waitForFailureForTesting(), "the land failed")
        expectJoinEnded(error, .landClosed)
        let ran = await keeper.currentState().log
        #expect(ran == [], "OnJoin ran")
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

extension KeeperJoinFlowTests {
    /// #1318: the record of a land without OnJoin has no `join` lifecycle entry for its joins
    /// (pinned as designed: a join is recorded only when the land has OnJoin), while a replay of
    /// the record reproduces the state. A replay doesn't track membership on any land, with or
    /// without OnJoin (`playerCount()` is 0 in a replay), so it isn't asserted.
    @Test("#1318: a join on a land without OnJoin leaves no join entry in the record; a replay reproduces the state")
    func noOnJoinLeavesNoJoinEntryAndReplaysTheState() async throws {
        func definition() -> LandDefinition<JoinFlowState> {
            Land("join-flow-no-onjoin", using: JoinFlowState.self) {
                ServerEvents { Register(JoinFlowNumberEvent.self) }
                Rules {
                    HandleAction(JoinFlowNumberAction.self) { state, action, ctx in
                        state.log.append("action:\(action.n)")
                        ctx.emitEvent(JoinFlowNumberEvent(n: action.n), to: .all)
                        return JoinFlowNumberAck(n: action.n)
                    }
                }
            }
        }
        let landID = "join-flow-no-onjoin:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(definition(), initialState: JoinFlowState(), landID: landID, recording: true)
        let keeper = land.keeper
        let recorder = try #require(await keeper.getReevaluationRecorder())
        try await land.join("p1", client: "s1")
        for n in 1...3 { _ = try await land.send(JoinFlowNumberAction(n: n), from: "p1", client: "s1") }
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: landID, landType: "join-flow-no-onjoin", createdAt: Date(timeIntervalSince1970: 1_800_000_000), metadata: [:],
            landDefinitionID: "join-flow-no-onjoin", rngSeed: await keeper.getRngSeed()))
        try await land.finish()
        await keeper.waitForRecorderSubmissionsForTesting()
        let frames = await recorder.getAllFrames()
        let joins = frames.flatMap(\.lifecycleEvents).filter { $0.kind == "join" }.map { "\($0.kind):\($0.playerID ?? "-")" }
        // A join is recorded only when the land has OnJoin (#1318, maintainer decision 2026-12-14):
        // with no handler it changes no state, and replay re-runs OnJoin for a game that keeps its
        // players in State. A numbered empty join would shift every later sequence.
        #expect(joins.isEmpty, "the record has no join entry: \(joins)")
        let liveState = await keeper.currentState().log
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("join-1318-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await recorder.save(to: path)
        let replay = try await KeeperReplay.replay(definition(), initialState: JoinFlowState(), record: try ReevaluationRecordFile.openSource(filePath: path))
        #expect(await replay.currentState().log == liveState, "the replay reproduces the state")
        await keeper.forceShutdown()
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
        expectJoinEnded(await joinFailure { _ = try await land.reply(of: pending) }, .landClosed)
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
        for label in ["initialization", "intake", "takeover"] {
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

@Suite("Keeper entry relists (#1622)", .timeLimit(.minutes(2)))
struct KeeperEntryRelistTests {
    private func capture(_ keeper: LandKeeper<JoinFlowState>) throws -> VoidRowLog<KeeperEntryNotice> {
        let notices = VoidRowLog<KeeperEntryNotice>()
        let sink = KeeperEntryNoticeSink()
        sink.setDeliver({ notice in notices.append(notice); return true }, report: { _ in })
        try #require(keeper.installEntryNoticeSink(sink))
        return notices
    }

    @Test("A started keeper reserves a relist credit and retires it on shutdown")
    func relistCreditLifetime() async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        try #require(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(keeper.mailCreditCounts?.reservedUnspent == 4)
        await keeper.forceShutdown()
        await keeper.waitUntilDrained()
        await keeper.waitForDrainTaskForTesting()
        keeper.requestEntryRelist()
        #expect(keeper.mailCreditCounts?.reservedUnspent == 0)
        #expect(keeper.mailCreditCounts?.creditedQueued == 0)
        #expect(keeper.mailCreditCounts?.ordinaryQueued == 0)
    }

    @Test("Recoveries coalesce until receipt, then re-arm before the first snapshot steps")
    func relistRearmsBeforeListing() async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        try #require(await join(keeper, "p1", client: "c1") == .allowed("p1"))
        let generation = try #require(await keeper.entrySession(for: PlayerID("p1"))?.generation)
        let notices = try capture(keeper)
        let core = try #require(keeper.liveTurns)
        let credits = try #require(keeper.credits)
        // The void follows the first relist in one mailbox take, before any queued input.
        credits.holdsForTesting.voidTaken = { [weak keeper] _ in
            #expect(notices.count == 0)
            keeper?.requestEntryRelist()
        }
        await core.postRelistThenVoid(keeper)
        let snapshot = KeeperEntryNotice.listed([PlayerID("p1"): generation], mark: generation)
        #expect(notices.values == [snapshot, snapshot])
        #expect(keeper.mailCreditCounts?.reservedUnspent == 4)
        await keeper.forceShutdown()
    }

    @Test("A queued relist survives intake close but endAll withdraws it", arguments: [false, true])
    func relistAtIntakeClose(end: Bool) async throws {
        let (keeper, _) = makeJoinFlowKeeper()
        try #require(await join(keeper, "p1", client: "c1") == .allowed("p1"))
        let core = try #require(keeper.liveTurns)
        let notices = try capture(keeper)
        await core.closeIntakeForTesting()
        await core.requestRelistAtClose(keeper, ending: end)
        #expect(notices.count == (end ? 0 : 1))
        if !end { await keeper.forceShutdown() }
    }

    @Test("Relisting adds no recorder submissions")
    func relistDoesNotRecord() async throws {
        let land = try await KeeperTestHarness(makeJoinFlowDefinition(JoinFlowLandShape()),
            initialState: JoinFlowState(), landID: "entry-relist", recording: true)
        let keeper = land.keeper
        try await land.join("p1", client: "c1")
        let notices = try capture(keeper)
        let core = try #require(keeper.liveTurns)
        let tracker = await keeper.recorderSubmissionsForTesting
        await keeper.waitForRecorderSubmissionsForTesting()
        let before = tracker.submittedCountForTesting
        await core.sendNoted(.awaitInitialized)
        let control = tracker.submittedCountForTesting - before
        let baseline = tracker.submittedCountForTesting
        keeper.requestEntryRelist()
        await core.sendNoted(.awaitInitialized)
        #expect(notices.count == 1)
        #expect(tracker.submittedCountForTesting - baseline == control)
        await keeper.forceShutdown()
    }
}

private extension LiveLandTurns {
    func postRelistThenVoid(_ keeper: LandKeeper<JoinFlowState>) {
        keeper.requestEntryRelist()
        keeper.requestEntryRelist()
        #expect(keeper.mailCreditCounts?.creditedQueued == 1)
        keeper.wakeVoidedJoins()
        sendNoted(.awaitInitialized)
    }

    func requestRelistAtClose(_ keeper: LandKeeper<JoinFlowState>, ending: Bool) {
        // Stage the same deferred input that a self-send would leave. The mailbox
        // take queues the list, then the segment admits deferred sends before
        // releasing inputs pinned to .land. Only the end withdraws the list.
        if ending { core.queued.push((.endCoreForTesting, nil, core.scopeEndClock)) }
        keeper.requestEntryRelist()
        sendNoted(.awaitInitialized)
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
    @Test("v6: a cancelled takeover parked on the leave is answered by its void alone", .callsOnly("the void's wake (wakeVoidedJoins, its credited slots), which 1d removes (census §3); by mail, AttemptEndByMailTests \"an attempt's end voids its mailed join wherever it waits\", place takeover"), arguments: [false, true])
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
    /// on it, each holding the keeper; the retirement in `drainEnded` (the only destruction site)
    /// breaks that cycle, and without it this row goes red (M-R6.1).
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
            // Retired by the destruction itself, before the keeper is dropped: the keeper's
            // deinit retires too (a keeper let go without a destruction), so the weak references
            // alone can't tell whether the drain retired (M-R6.1).
            #expect(keeper.credits?.stateForTesting.ended == true, "the destruction didn't retire the credits")
            // A void after the retirement falls back to the `.joinCallerCancelled` input (an ended
            // core refuses it): after a deinit's retirement the core can outlive its keeper.
            #expect(keeper.credits?.postVoid() == false, "a void after the retirement must fall back, not vanish")
            let counts = keeper.mailCreditCounts
            #expect(counts?.ordinaryQueued == 0 && counts?.reservedUnspent == 0 && counts?.creditedQueued == 0, "credits left after the destruction: \(String(describing: counts))")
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

    /// v2 (§R5.3, §R6.9): J1's void is taken by a mail step (`handleMail`); J2 is cancelled in
    /// the scan J1's void queued, after the flags were read. J2's void posts again and a later
    /// scan ends it. A `handleMail` that didn't re-arm would leave the bit set and post nothing.
    @Test("v2: a void set after a mail step's scan read the flags is carried by its own mail", .callsOnly("the void's wake (wakeVoidedJoins, its credited slots), which 1d removes (census §3); by mail there is no shared flag and no scan, each end is its own guaranteed message: AttemptEndByMailTests \"G-Q3-1 on the keeper: 100 ends posted at once, each leaves its entry and is answered once\""), arguments: [false, true])
    func voidAfterMailStepScan(tick: Bool) async throws {
        let rig = try await VoidRig(tick: tick, players: 2)
        defer { rig.open() }
        let scans = VoidRowLog<Int>()
        await rig.onScan { [tasks = rig.tasks] in if scans.count == 0 { scans.append(1); tasks[1].cancel() } }
        rig.tasks[0].cancel()
        await rig.expectAllCancelled()
        #expect(rig.consumers.values.first == .mailStep, "J1's void: \(rig.consumers.values)")
        #expect(rig.consumers.values.count == 2, "one void per cancel: \(rig.consumers.values)")
        rig.expectAtRest()
    }

    /// v1 (§R5.3, §R6.9): as v2, with a third join: J2's void is taken by an in-step take (the
    /// woken flow's step), and J3 is cancelled in the scan that void queued. M-V2 (only
    /// `handleMail` re-arms) leaves the bit set after the in-step take: J3's void posts nothing.
    @Test("v1: a void set after an in-step take's scan read the flags is carried by its own mail", .callsOnly("the void's wake (wakeVoidedJoins, its credited slots), which 1d removes (census §3); by mail there is no shared flag and no scan, each end is its own guaranteed message: AttemptEndByMailTests \"G-Q3-1 on the keeper: 100 ends posted at once, each leaves its entry and is answered once\""), arguments: [false, true])
    func voidAfterInStepTakeScan(tick: Bool) async throws {
        let rig = try await VoidRig(tick: tick, players: 3)
        defer { rig.open() }
        let scans = VoidRowLog<Int>()
        await rig.onScan { [tasks = rig.tasks] in
            let n = scans.count
            scans.append(n)
            if n == 0 { tasks[1].cancel() } else if n == 1 { tasks[2].cancel() }
        }
        rig.tasks[0].cancel()
        await rig.expectAllCancelled()
        #expect(Array(rig.consumers.values.prefix(2)) == [.mailStep, .inStepTake], "J1's then J2's void: \(rig.consumers.values)")
        #expect(rig.consumers.values.count == 3, "one void per cancel: \(rig.consumers.values)")
        rig.expectAtRest()
    }

    /// v3 (§R5.3): J2 is cancelled after J1's consumer re-armed and cleared, before its scan's
    /// input runs. Its void posts (the bit is clear); the scan sees J2's flag too, so the extra
    /// mail's scan finds nothing: at most one extra wake.
    @Test("v3: a void between the clear and the scan is seen by that scan, with at most one extra wake", .callsOnly("the void's wake (wakeVoidedJoins, its credited slots), which 1d removes (census §3); by mail there is no shared flag and no scan, each end is its own guaranteed message: AttemptEndByMailTests \"G-Q3-1 on the keeper: 100 ends posted at once, each leaves its entry and is answered once\""), arguments: [false, true])
    func voidBetweenClearAndScan(tick: Bool) async throws {
        let rig = try await VoidRig(tick: tick, players: 2)
        defer { rig.open() }
        let once = VoidRowLog<Int>()
        rig.credits.holdsForTesting.voidTaken = { [consumers = rig.consumers, tasks = rig.tasks] consumer in
            consumers.append(consumer)
            if once.count == 0 { once.append(1); tasks[1].cancel() }
        }
        rig.tasks[0].cancel()
        await rig.expectAllCancelled()
        #expect(rig.consumers.values.count == 2, "J2's void posted once: \(rig.consumers.values)")
        rig.expectAtRest()
    }

    /// v4 (§R5.3, §R6.9): J2 is cancelled after J1's void was taken, before its consumer's
    /// re-arm: the bit is still set, so J2's setter posts nothing and the scan J1's consumer
    /// queues sees J2's flag. Then J3 is cancelled at rest: its void must post. M-V1 (clear, a
    /// hold, then re-arm, in two critical sections) lets J2's setter find the bit clear and no
    /// credit there, set the bit and post nothing, so J3's void posts nothing either.
    @Test("v4: a void before the re-arm is seen by the scan, and the next void still posts", .callsOnly("the void's wake (wakeVoidedJoins, its credited slots), which 1d removes (census §3); by mail there is no shared flag and no scan, each end is its own guaranteed message: AttemptEndByMailTests \"G-Q3-1 on the keeper: 100 ends posted at once, each leaves its entry and is answered once\""), arguments: [false, true])
    func voidBeforeRearm(tick: Bool) async throws {
        let rig = try await VoidRig(tick: tick, players: 3)
        defer { rig.open() }
        let once = VoidRowLog<Int>()
        rig.credits.holdsForTesting.voidConsumerBeforeRearm = { [tasks = rig.tasks] in
            if once.count == 0 { once.append(1); tasks[1].cancel() }
        }
        rig.tasks[0].cancel()
        await rig.expectCancelled([0, 1])
        #expect(rig.consumers.values.count == 1, "J2's setter found the bit set and posted nothing: \(rig.consumers.values)")
        rig.tasks[2].cancel()
        await rig.expectCancelled([2])
        #expect(rig.consumers.values.count == 2, "J3's void posted: \(rig.consumers.values)")
        rig.expectAtRest()
    }

    #if DEBUG
    /// v5 (§R5.3): the keeper's 8 ordinary slots full (every ordinary mail is a failure, held
    /// behind a held edge wake): a cancel's void still lands, in its credited slot. The land then
    /// fails with the held mail, and the cancelled join is answered either way.
    @Test("v5: with the ordinary slots full, the void still lands in its credited slot", .callsOnly("the void's wake (wakeVoidedJoins, its credited slots), which 1d removes (census §3); by mail, GuaranteedMailTests \"gm2: ordinary mail is refused at its capacity, and only there, while guaranteed mail fills the queue\""), arguments: [false, true])
    func voidLandsWithOrdinarySlotsFull(tick: Bool) async throws {
        let rig = try await VoidRig(tick: tick, players: 1)
        defer { rig.open() }
        let edge = TestGate()
        defer { edge.open() }
        await rig.core.holdEdgeWakesForVoidRows(edge)
        var stored = 0
        while rig.core.post(.landFailure(LandFailure(kind: .syncPlan, detail: "fill-\(stored)", position: LandFailurePosition(stage: .syncPhase)))) { stored += 1 }
        #expect(stored == 8, "the ordinary capacity: \(stored)")
        rig.tasks[0].cancel()
        let counts = try #require(rig.keeper.mailCreditCounts)
        #expect(counts.ordinaryQueued == 8 && counts.creditedQueued == 1, "the void's credited post: \(counts)")
        edge.open()
        #expect(await valueWithinHangBound(rig.tasks[0]) != nil, "the cancelled join was never answered")
        #expect(await rig.keeper.waitForFailureForTesting(), "the held failure mail never applied")
    }
    #endif

    /// v8 per kind (§R6.10): a started, idle, tickless keeper. The reports are all of one kind,
    /// through its reporter (`notePendingFailure`, `submitLandFailure`): the first claims that
    /// kind's credit, and the rest post ordinary mail. The land fails with the claimant's cause
    /// ("report 0"), and with one report the claimant alone is there to apply. M-V3 (a claimed
    /// note only notes) leaves a note noted and never applied.
    @Test("v8 per kind: an idle tickless land fails on its kind's claimed first failure", arguments: [KeeperFailureKind.note, .submit], [1, 9])
    func idleTicklessLandFailsOnClaimedFailure(kind: KeeperFailureKind, reports: Int) async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape())
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let credits = try #require(keeper.credits)
        let taken = VoidRowLog<KeeperFailureKind>()
        credits.holdsForTesting.claimTaken = { kind, _ in taken.append(kind) }
        switch kind {
        case .note:
            // All reports in one job on the core, so no wake drains the mailbox between them.
            await reportFailures(core, keeper, count: reports, prefix: "report")
        case .submit:
            for i in 0..<reports { await keeper.submitLandFailure(failureNamed("report \(i)")) }
        }
        let state = credits.stateForTesting
        #expect(state.claimed(kind) && !state.claimed(kind == .note ? .submit : .note), "only the reports' kind claims: \(state)")
        #expect(await keeper.waitForFailureForTesting(), "the land never failed: its claimed failure was not applied")
        #expect(keeper.failure?.detail == "report 0", "the claimant is the cause: \(String(describing: keeper.failure))")
        #expect(taken.values.contains(kind), "the claimed mail was never taken as its kind: \(taken.values)")
    }

    #if DEBUG
    /// v8, the claimed submit at a full mailbox: with the edge wake held, eight ordinary
    /// submits fill the mailbox and a ninth ordinary post is refused; the keeper's first submit
    /// then claims the submit credit and is accepted, and its mail is taken as a submit. (The
    /// cause is the first fill, which the claimant follows; v8 per kind shows the claimant's
    /// cause.)
    @Test("v8 claimed submit: a full mailbox can't refuse the first submit; it is taken as a submit")
    func fullMailboxClaimedSubmitIsTaken() async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape())
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let credits = try #require(keeper.credits)
        let taken = VoidRowLog<KeeperFailureKind>()
        credits.holdsForTesting.claimTaken = { kind, _ in taken.append(kind) }
        let edge = TestGate()
        defer { edge.open() }
        await core.holdEdgeWakesForVoidRows(edge)
        let posted = await postSubmitted(core, count: 9, prefix: "fill")
        #expect(posted == Array(repeating: true, count: 8) + [false], "the ordinary slots fill: \(posted)")
        await keeper.submitLandFailure(failureNamed("claimant"))
        #expect(credits.stateForTesting.submitClaimed, "the submit didn't claim")
        let counts = try #require(keeper.mailCreditCounts)
        #expect(counts.ordinaryQueued == 8 && counts.creditedQueued == 1, "the claimed submit was accepted: \(counts)")
        edge.open()
        #expect(await keeper.waitForFailureForTesting(), "the land never failed")
        #expect(await keeper.waitUntilMailCountsSettle(), "mail left: \(String(describing: keeper.mailCreditCounts))")
        #expect(taken.values == [.submit], "the claimed submit was taken as a submit: \(taken.values)")
    }

    /// v7 (§R5.3, §R6.10): mixed kinds at saturation, a join's commit pending. With the edge
    /// wake held, while the join's CanJoin resolver is held:
    /// - claimant `.note`: a note claims the note credit, the first submit claims the submit
    ///   credit, eight more submits fill the ordinary slots, and a second note is refused;
    /// - claimant `.submit` (Codex's row on #1508 r2): a submit claims the submit credit, eight
    ///   more submits fill the ordinary slots, and then a note claims the note credit.
    /// The join then resumes, and the claimed note, taken before its commit, stops it and is
    /// the cause. A single shared failure credit refuses the note in the `.submit` case, and the
    /// join commits behind the queued submits.
    ///
    /// The consumers are pinned, deterministic by construction. The edge wake is held, so the
    /// join's completion entry is the first taker; an entry takes mail under a fresh budget of
    /// `mailbox.capacity` (8), in FIFO order (TurnActor.swift:145, :296), as mail steps. Ten
    /// mails are stored: with a note claimant both claims are near the head and the mail steps
    /// take them; with a submit claimant the note is tenth, past the budget, and the join step's
    /// final check takes it (the in-step take) in the same entry. A change to the budget or to
    /// the post order shows here.
    @Test("v7: at saturation a claimed note still stops a commit, whichever kind claimed first", arguments: [KeeperFailureKind.note, .submit])
    func claimedFailureStopsTheCommitAtSaturation(claimant: KeeperFailureKind) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldResolver: true))
        await keeper.awaitInitialization()
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let core = try #require(keeper.liveTurns)
        let credits = try #require(keeper.credits)
        let taken = VoidRowLog<String>()
        credits.holdsForTesting.claimTaken = { kind, consumer in taken.append("\(kind):\(consumer)") }
        let joining = Task { await join(keeper, "p1", client: "a") }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("CanJoin's resolver: not reached"); return }
        let edge = TestGate()
        defer { edge.open() }
        await core.holdEdgeWakesForVoidRows(edge)
        switch claimant {
        case .note:
            keeper.notePendingFailure(failureNamed("noted"))
            for i in 0..<9 { await keeper.submitLandFailure(failureNamed("fill \(i)")) }
            keeper.notePendingFailure(failureNamed("refused"))
        case .submit:
            for i in 0..<9 { await keeper.submitLandFailure(failureNamed("fill \(i)")) }
            keeper.notePendingFailure(failureNamed("noted"))
        }
        let counts = try #require(keeper.mailCreditCounts)
        #expect(counts.ordinaryQueued == 8 && counts.creditedQueued == 2, "both claims credited, the slots full: \(counts)")
        gate.open()
        guard let answer = await valueWithinHangBound(joining) else { Issue.record("the join was never answered"); return }
        #expect(answer != .allowed("p1"), "the join committed on a failed land: \(answer)")
        let order = claimant == .note ? ["note:mailStep", "submit:mailStep"] : ["submit:mailStep", "note:inStepTake"]
        #expect(taken.values == order, "the claims' consumers: \(taken.values)")
        edge.open()
        #expect(await keeper.waitForFailureForTesting(), "the land never failed")
        #expect(keeper.failure?.detail == "noted", "the claimed note is the cause: \(String(describing: keeper.failure))")
    }
    #endif

    /// v9 per kind (§R6.10): two reporters of one kind, on dedicated threads. A is held inside
    /// the claim's critical section, after it took the claim and before its post; B is let go
    /// from a hold right before its `lock()`, so it is about to contend, and blocks on the lock.
    /// Then A is released: A's claimed mail is published first, B's ordinary mail after it, and
    /// A is the first cause. M-V5 (the post after the unlock) lets B post first. A submit's
    /// reporter runs on the keeper's actor, which serializes two submits, so the row runs its
    /// body (claim, else the ordinary post) on the threads.
    @Test("v9 per kind: the claimant is the first cause", arguments: [KeeperFailureKind.note, .submit])
    func claimantIsTheFirstCause(kind: KeeperFailureKind) async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape())
        await keeper.awaitInitialization()
        let credits = try #require(keeper.credits)
        let aHeld = DispatchSemaphore(value: 0), aRelease = DispatchSemaphore(value: 0)
        let bAtLock = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        // Each hold fires once, by order, not by thread name (with name checks the row hung on a
        // 4-core Linux runner; order needs no platform's thread naming): A is the only reporter
        // until it is held, so the first claim inside the lock is A's; B starts after that, so
        // the second report before the lock is B's.
        let aInside = OneShot(), beforeLock = Countdown(2)
        credits.holdsForTesting.claimInsideBeforePost = { _ in
            guard aInside.fire() else { return }
            // blocking-wait: own thread (a one-shot hold on the row's Thread)
            aHeld.signal(); aRelease.wait()
        }
        credits.holdsForTesting.claimBeforeLock = { _ in
            guard beforeLock.reachesZero() else { return }
            bAtLock.signal()
        }
        let a = Thread { reportOffActor(keeper, kind, failureNamed("A")); done.signal() }
        let b = Thread { reportOffActor(keeper, kind, failureNamed("B")); done.signal() }
        a.start()
        await waitOnThread(aHeld)
        b.start()
        await waitOnThread(bAtLock)
        aRelease.signal()
        await waitOnThread(done)
        await waitOnThread(done)
        #expect(credits.stateForTesting.claimed(kind))
        #expect(await keeper.waitForFailureForTesting(), "the land never failed")
        #expect(keeper.failure?.detail == "A", "the claimant is the first cause: \(String(describing: keeper.failure))")
    }

    /// r25d (§R6.1, Codex B6): a claim of each kind contending with the retirement on the one
    /// lock, each order forced. Claim first: the claimant is held inside its critical section
    /// while the retirement waits to take the lock; released, it posts its claimed mail, then the
    /// retirement runs. Retirement first: the retirement is held under the lock while the
    /// reporter is about to take it; released, the claim finds the credits retired and the
    /// reporter posts its ordinary mail. Either way the failure applies with the reporter's cause
    /// (the land wasn't destroyed: the row calls the retirement itself), and once the land has
    /// failed and drained no credit or mail is left.
    @Test("r25d: a claim of each kind contending with the retirement, each order: published or not, applied, nothing left", arguments: [KeeperFailureKind.note, .submit], [true, false])
    func claimRacingTheRetirement(kind: KeeperFailureKind, claimFirst: Bool) async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape())
        await keeper.awaitInitialization()
        let credits = try #require(keeper.credits)
        let firstHeld = DispatchSemaphore(value: 0), firstRelease = DispatchSemaphore(value: 0)
        let secondAtLock = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        // Each hold fires once, on the first call of its kind, not by thread name (see v9): the
        // row's reporter is the only claimant and its retire thread the first retirement (the
        // drain's own `retire` comes after the failure applies, so after both threads ended).
        let claimInside = OneShot(), retireInside = OneShot(), claimLock = OneShot(), retireLock = OneShot()
        credits.holdsForTesting.claimInsideBeforePost = { _ in
            guard claimFirst, claimInside.fire() else { return }
            // blocking-wait: own thread (a one-shot hold on the row's Thread)
            firstHeld.signal(); firstRelease.wait()
        }
        credits.holdsForTesting.retireInsideLock = {
            guard !claimFirst, retireInside.fire() else { return }
            // blocking-wait: own thread (a one-shot hold on the row's Thread)
            firstHeld.signal(); firstRelease.wait()
        }
        credits.holdsForTesting.claimBeforeLock = { _ in
            guard !claimFirst, claimLock.fire() else { return }
            secondAtLock.signal()
        }
        credits.holdsForTesting.retireBeforeLock = {
            guard claimFirst, retireLock.fire() else { return }
            secondAtLock.signal()
        }
        let reporter = Thread { reportOffActor(keeper, kind, failureNamed("racer")); done.signal() }
        let retire = Thread { credits.retire(); done.signal() }
        let (first, second) = claimFirst ? (reporter, retire) : (retire, reporter)
        first.start()
        await waitOnThread(firstHeld)
        second.start()
        await waitOnThread(secondAtLock)
        firstRelease.signal()
        await waitOnThread(done)
        await waitOnThread(done)
        let state = credits.stateForTesting
        #expect(state.ended, "the retirement ran: \(state)")
        #expect(state.claimed(kind) == claimFirst, "publication: claimed only when the claim took the lock first: \(state)")
        #expect(await keeper.waitForFailureForTesting(), "application: the reporter's failure never applied")
        #expect(keeper.failure?.detail == "racer", "application: \(String(describing: keeper.failure))")
        await keeper.waitUntilDrained()
        await keeper.waitForDrainTaskForTesting()
        #expect(await keeper.waitUntilMailCountsSettle(), "reclamation: \(String(describing: keeper.mailCreditCounts))")
    }

    /// r25e (§R6.1, rev 7): a teardown link fails before the drain's `end` (the `notify` link's
    /// run throws), so the `end` link never runs and `drainFlowEndIfDone` finishes the
    /// destruction. The credits are retired in its `drainEnded`, right after the drain and before
    /// the keeper is dropped. M-R7.1 (no retirement in `drainEnded`) leaves them armed.
    @Test("r25e: a teardown link that fails before the drain's end still retires the credits", arguments: [false, true])
    func failedTeardownLinkRetiresTheCredits(tick: Bool) async throws {
        let (keeper, _) = makeJoinFlowKeeper(JoinFlowLandShape(tick: tick))
        #expect(try await keeper.stepTicks { await join(keeper, "p1", client: "a") } == .allowed("p1"))
        let reads = try #require(keeper.liveTurns?.keeperBehavior.flowReads)
        let failed = VoidRowLog<String>()
        reads.drainLinkFailureForTesting = { link in failed.append(link); return CancellationError() }
        #expect(reads.credits.stateForTesting.voidArmed && reads.credits.stateForTesting.noteArmed && reads.credits.stateForTesting.submitArmed, "control: the three credits (void, note, submit) armed before the destruction")
        await keeper.forceShutdown()
        await keeper.waitUntilDrained()
        await keeper.waitForDrainTaskForTesting()
        #expect(failed.values == ["notify"], "the teardown's notify link didn't fail: \(failed.values)")
        #expect(reads.credits.stateForTesting.ended, "the failed teardown didn't retire the credits")
        let counts = keeper.mailCreditCounts
        #expect(counts?.ordinaryQueued == 0 && counts?.reservedUnspent == 0 && counts?.creditedQueued == 0, "credits left after the failed teardown: \(String(describing: counts))")
    }

    /// r25c (§R6.1), the setter's half: a setter held after it took the void credit and
    /// unlocked, before its post, while the land is destroyed. The retirement leaves the
    /// transferred credit charged (`reservedUnspent` 1); once the setter posts and the mail is
    /// taken, no re-arm follows, the counts are (0, 0, 0) and the keeper and core are released.
    @Test("r25c: a void setter held across the destruction: no re-arm after the retirement, then nothing held", arguments: [false, true])
    func setterHeldAcrossTheRetirement(tick: Bool) async throws {
        weak var weakCore: LiveLandTurns?
        do {
            let rig = try await VoidRig(tick: tick, players: 1)
            defer { rig.open() }
            let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            // One-shot, so only the test's setter Thread below can reach the hold: a post from the
            // keeper's own executor passes (#1721).
            let setterOnce = OneShot()
            rig.credits.holdsForTesting.voidSetterAfterUnlock = {
                guard setterOnce.fire() else { return }
                // blocking-wait: own thread (a one-shot hold on the row's setter Thread)
                held.signal(); release.wait()
            }
            // The test setter, on a dedicated thread (it blocks there, so not a cooperative-pool
            // task, and not a task's cancel, whose handler runs under that task's status lock).
            let credits = rig.credits
            Thread { _ = credits.postVoid() }.start()
            // blocking-wait: own thread (this Thread; the row awaits it)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in Thread { held.wait(); c.resume() }.start() }
            rig.open()
            let task = rig.tasks[0]
            // The takeover finishes once its old entry's leave ends (a tick land's on a tick).
            let joined = try await rig.keeper.stepTicks { await task.value }
            #expect(joined == .allowed("p1"), "\(joined)")
            await rig.keeper.forceShutdown()
            await rig.keeper.waitUntilDrained()
            #expect(rig.credits.stateForTesting.ended, "the destruction retired the credits")
            #expect(rig.keeper.mailCreditCounts?.reservedUnspent == 1, "the held setter's credit stays charged: \(String(describing: rig.keeper.mailCreditCounts))")
            rig.credits.holdsForTesting.voidSetterAfterUnlock = nil
            release.signal()
            #expect(await rig.keeper.waitUntilMailCountsSettle(), "the late void mail was never taken: \(String(describing: rig.keeper.mailCreditCounts))")
            #expect(!rig.credits.stateForTesting.voidArmed, "a re-arm after the retirement")
            weakCore = rig.keeper.liveTurns
        }
        var released = false
        for _ in 0..<10_000 {
            if weakCore == nil { released = true; break }
            await Task.yield() // wall-clock: a weak reference has no event to wait on; the bound is a yield count (#1466 d13c)
        }
        #expect(released, "the destroyed land's core is still held")
    }
}

/// The void rows' rig (#546 B3-3d PR 1a): `players` players joined, each with a takeover parked
/// on its old entry's held OnLeave; the consumers recorded.
private struct VoidRig {
    let keeper: LandKeeper<JoinFlowState>
    let core: LiveLandTurns
    let credits: KeeperCredits
    let tasks: [Task<JoinFlowOutcome, Never>]
    let consumers: VoidRowLog<KeeperVoidConsumer>
    let players: [PlayerID]
    private let leaveGate: TestGate

    init(tick: Bool, players count: Int) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(JoinFlowLandShape(heldLeaveResolver: true, tick: tick))
        self.keeper = keeper
        consumers = VoidRowLog()
        leaveGate = JoinFlowGates.gate("\(landID):leave")
        players = (1...count).map { PlayerID("p\($0)") }
        for (i, player) in players.enumerated() {
            let outcome = try await keeper.stepTicks { await join(keeper, player.rawValue, client: "old-\(i)") }
            #expect(outcome == .allowed(player.rawValue))
        }
        tasks = players.enumerated().map { i, player in Task { await join(keeper, player.rawValue, client: "new-\(i)") } }
        #expect(await leaveGate.waitForArrivals(count, within: .seconds(10)), "the old entries' OnLeave resolvers")
        for player in players { await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }
        core = try #require(keeper.liveTurns)
        credits = try #require(keeper.credits)
        let consumers = self.consumers
        credits.holdsForTesting.voidTaken = { consumers.append($0) }
    }

    func open() { leaveGate.open() }

    func onScan(_ hook: @escaping @Sendable () -> Void) async {
        // The core keeps the hook: hold the keeper weakly, so the hook makes no cycle.
        await core.onJoinCallerCancelledScannedForTesting { [weak keeper] in
            #expect((keeper?.mailCreditCounts?.creditedQueued ?? 0) <= 1, "more than one void outstanding")
            hook()
        }
    }

    func expectCancelled(_ indices: [Int]) async {
        for i in indices {
            guard let answer = await valueWithinHangBound(tasks[i]) else { Issue.record("J\(i + 1) was never answered"); continue }
            #expect(answer == .other(String(describing: CancellationError())), "J\(i + 1): \(answer)")
        }
    }

    func expectAllCancelled() async { await expectCancelled(Array(tasks.indices)) }

    /// After the last answer: no join parked on a leave, the void credit armed, the bit clear,
    /// and only the four standing reservations charged.
    func expectAtRest() {
        let state = credits.stateForTesting
        #expect(state.voidArmed && !state.voidPending && state.noteArmed && state.submitArmed, "\(state)")
        let counts = keeper.mailCreditCounts
        #expect(counts?.reservedUnspent == 4 && counts?.creditedQueued == 0, "\(String(describing: counts))")
    }
}

/// A list appended from any thread (the rows' seams run on the core's executor).
final class VoidRowLog<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.withLock { items.append(item) } }
    var values: [T] { lock.withLock { items } }
    var count: Int { lock.withLock { items.count } }
}

extension LiveLandTurns {
    /// Calls `hook` in each `.joinCallerCancelled` scan, after it read the callers' flags.
    func onJoinCallerCancelledScannedForTesting(_ hook: (@Sendable () -> Void)?) {
        store.testHooks.joinCallerCancelledScanned = hook
    }
}

extension LiveLandTurns {
    #if DEBUG
    /// Holds each post's edge wake at its start until `gate` opens (debug builds only call the seam).
    func holdEdgeWakesForVoidRows(_ gate: TestGate) {
        core.hooks.onEdgeWakeHoldForTesting = { { await gate.arrive() } }
    }
    #endif
}

extension LandKeeper {
    /// Waits, by entries on the core, until no credit is reserved unspent and no credited or
    /// ordinary mail is queued; false after the hang bound.
    func waitUntilMailCountsSettle() async -> Bool {
        for _ in 0..<10_000 {
            if let counts = mailCreditCounts, counts == (0, 0, 0) { return true }
            await Task.yield() // wall-clock: the mailbox's counts have no event to wait on; the bound is a yield count
        }
        return false
    }
}

extension LandKeeper {
    /// The keeper's stored mail credits (#546 B3-3d PR 1a); nil off the core path.
    nonisolated var credits: KeeperCredits? { liveTurns?.keeperBehavior.flowReads?.credits }

    /// The core mailbox's credit counts (D0): ordinary mail queued, credits reserved and
    /// unspent, credited mail queued.
    nonisolated var mailCreditCounts: (ordinaryQueued: Int, reservedUnspent: Int, creditedQueued: Int)? {
        liveTurns?.mailbox?.creditCountsForTesting
    }
}

/// Reports `count` failures through the keeper's nonisolated entry, in one job on the core.
private func reportFailures(_ core: isolated LiveLandTurns, _ keeper: LandKeeper<JoinFlowState>, count: Int, prefix: String) {
    for i in 0..<count {
        keeper.notePendingFailure(LandFailure(kind: .syncPlan, detail: "\(prefix) \(i)", position: LandFailurePosition(stage: .syncPhase)))
    }
}

/// True on the first call only: a test hold that fires once, by order, on whatever thread
/// makes the first call.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}

/// True on the call that brings the count to zero, and on no other.
private final class Countdown: @unchecked Sendable {
    private let lock = NSLock()
    private var left: Int
    init(_ count: Int) { left = count }
    func reachesZero() -> Bool { lock.withLock { left -= 1; return left == 0 } }
}

/// Waits for `semaphore` on a dedicated thread, so no cooperative-pool thread blocks.
private func waitOnThread(_ semaphore: DispatchSemaphore) async {
    // blocking-wait: own thread (this Thread; the caller awaits it)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in Thread { semaphore.wait(); c.resume() }.start() }
}

/// Posts `count` ordinary submitted-failure mail from inside one job on the core, bypassing the
/// claim (the reporters' ordinary post). The posts' results, in order.
private func postSubmitted(_ core: isolated LiveLandTurns, count: Int, prefix: String) -> [Bool] {
    (0..<count).map { core.post(.landFailureSubmitted(LandFailure(kind: .syncPlan, detail: "\(prefix) \($0)", position: LandFailurePosition(stage: .syncPhase)))) }
}

private func failureNamed(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

/// A report of `kind` from a thread off the keeper's actor: a note through its nonisolated
/// reporter; a submit through its reporter's body (`submitLandFailure` claims the submit
/// credit, else posts its ordinary mail), since the reporter itself runs on the actor.
private func reportOffActor(_ keeper: LandKeeper<JoinFlowState>, _ kind: KeeperFailureKind, _ failure: LandFailure) {
    switch kind {
    case .note:
        keeper.notePendingFailure(failure)
    case .submit:
        guard let core = keeper.liveTurns else { return }
        if core.keeperBehavior.flowReads?.credits.claimFailure(failure, kind: .submit) == true { return }
        _ = core.post(.landFailureSubmitted(failure))
    }
}
