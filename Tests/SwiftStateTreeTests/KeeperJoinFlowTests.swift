// Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift
//
// #954 5b-2b-1: the join as a flow (`KEEPER_JOIN_PATH=flow`), beside today's `joinDrive`
// (`.drive`). Each case runs on both paths and names where they must agree, or, for a decided
// differential, what each must answer (plan §7.5, rev 0.5.18). Lands are tickless unless a case
// says otherwise: a tick land's `.flow` join is answered at its commit's input turn (§5c, D62).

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
/// `JoinFlowGates.gate("<land>:<client>")`; others pass (the stale-check cases 7a, 7c).
struct JoinFlowClientHeldResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        if ctx.clientID.rawValue.hasPrefix("h") {
            await JoinFlowGates.gate("\(ctx.landID):\(ctx.clientID.rawValue)").arrive()
        }
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

/// An OnLeave resolver that holds the leave of a client whose ID starts with "k" (a kicked
/// holder) on `JoinFlowGates.gate("<land>:leave")` (Review's condition 4 on G2).
struct JoinFlowHeldLeaveResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        if ctx.clientID.rawValue.hasPrefix("k") {
            await JoinFlowGates.gate("\(ctx.landID):leave").arrive()
        }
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
    /// CanJoin: nil allows the requested player; "deny" denies; any other value maps every
    /// join to that player.
    var canJoin: String?
    var canJoinResolver = false
    var onJoinResolver = false
    /// CanJoin's resolver waits on the land's gate (`JoinFlowGates`).
    var heldResolver = false
    /// CanJoin's resolver held per client (`JoinFlowClientHeldResolver`).
    var clientHeldResolver = false
    /// OnFinalize records the log it sees (`JoinFlowFinalizeSeen`, case 5).
    var recordsFinalize = false
    /// OnLeave's resolver holds a kicked holder's leave (`JoinFlowHeldLeaveResolver`).
    var heldLeave = false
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
                CanJoin(resolvers: JoinFlowHeldResolver.self) { _, session, _, _ in
                    joinFlowDecision(shape, session)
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
            if shape.heldLeave {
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
    }
}

private func joinFlowDecision(_ shape: JoinFlowLandShape, _ session: PlayerSession) -> JoinDecision {
    switch shape.canJoin {
    case nil: .allow(playerID: PlayerID(session.playerID))
    case "deny"?: .deny(reason: "no")
    case "mapX"?:
        // Requested names starting with "x" map to P; the rest join as themselves.
        .allow(playerID: PlayerID(session.playerID.hasPrefix("x") ? "P" : session.playerID))
    case "mapDevice"?:
        // A session on device "m" maps to P, whatever it requested; the rest join as themselves.
        .allow(playerID: PlayerID(session.deviceID == "m" ? "P" : session.playerID))
    case let mapped?: .allow(playerID: PlayerID(mapped))
    }
}

private func makeJoinFlowKeeper(_ path: KeeperJoinPath, _ shape: JoinFlowLandShape = JoinFlowLandShape()) -> (LandKeeper<JoinFlowState>, String) {
    let landID = "join-flow:\(UUID().uuidString)"
    let keeper = KeeperJoinPath.$forNewKeepers.withValue(path) {
        LandKeeper<JoinFlowState>(
            definition: makeJoinFlowDefinition(shape),
            initialState: JoinFlowState(),
            autoStartLoops: false,
            landID: landID
        )
    }
    return (keeper, landID)
}

/// A port whose next admission re-enters the keeper, which the re-entry sentinel refuses (case 2).
private final class JoinFlowReentryTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private weak var reentryKeeper: LandKeeper<JoinFlowState>?
    private weak var failingKeeper: LandKeeper<JoinFlowState>?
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
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        if let keeper = lock.withLock({ () -> LandKeeper<JoinFlowState>? in defer { reentryKeeper = nil }; return reentryKeeper }) {
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the admission's re-entry the sentinel refuses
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

/// `attempt`: the router's attempt number the join carries (G1, plan rev 0.5.19); nil for a
/// direct join.
private func join(_ keeper: LandKeeper<JoinFlowState>, _ player: String, client: String, device: String? = nil, attempt: UInt64? = nil) async -> JoinFlowOutcome {
    do {
        let outcome = try await keeper.joinReportingAdmission(
            session: PlayerSession(playerID: player, deviceID: device, isVerified: true),
            clientID: ClientID(client),
            sessionID: SessionID(client),
            services: LandServices(),
            admitThroughTransport: false,
            intake: nil,
            routerAttempt: attempt,
            attemptEnded: nil,
            inserted: nil
        )
        // A stale refusal (#234) changed nothing; its decision is not the land's answer.
        if outcome.refusedStale { return .other("refusedStale") }
        switch outcome.decision {
        case let .allow(playerID): return .allowed(playerID.rawValue)
        case let .deny(reason): return .denied(reason)
        }
    } catch JoinError.roomIsFull {
        return .roomIsFull
    } catch {
        return .other(String(describing: error))
    }
}

@Suite("The join as a flow, beside joinDrive (#954 5b-2b-1)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperJoinFlowTests {
    static let paths: [KeeperJoinPath] = [.drive, .flow]

    @Test("A fresh join is admitted and runs OnJoin once, on both paths", arguments: paths)
    func freshJoin(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path)
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a"])
        #expect(await keeper.joinFlowRowCountForCase() == 0, "c1: the join's row ends with the join")
    }

    @Test("A denied join answers the reason, inserts nobody and runs no OnJoin, on both paths", arguments: paths)
    func deniedJoin(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "deny"))
        #expect(await join(keeper, "p1", client: "a") == .denied("no"))
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0, "c1: a refusal ends the row")
    }

    @Test("A full land refuses with roomIsFull, on both paths", arguments: paths)
    func fullLand(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p2", client: "b") == .roomIsFull)
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    @Test("A duplicate login takes over: one leave of the old client, then the new join, on both paths (Review's a1, a3)", arguments: paths)
    func takeover(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p1", client: "b") == .allowed("p1"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a", "leave:p1:a", "join:p1:b"])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    @Test("CanJoin's mapping inserts the mapped player, on both paths", arguments: paths)
    func mappedJoin(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "mapped"))
        #expect(await join(keeper, "p1", client: "a") == .allowed("mapped"))
        #expect(await keeper.currentState().log == ["join:mapped:a"])
    }

    /// Review's a3: the takeover starts one leave, and the old session's own disconnect after it
    /// adds none (its entry is the new session's by then).
    @Test("A takeover starts exactly one leave; the old session's disconnect afterwards adds none, on both paths (Review's a3)", arguments: paths)
    func takeoverOneLeave(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path)
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p1", client: "b") == .allowed("p1"))
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("a"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a", "leave:p1:a", "join:p1:b"])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// G1 (plan rev 0.5.19): an attempted join's mark goes with the last live attempt older than
    /// it, and D55's table held no capacity: two attempted joins of different players racing the
    /// last slot get exactly one roomIsFull.
    @Test("Two attempted joins race the last slot: exactly one roomIsFull, and no mark is left (G1)", arguments: paths)
    func attemptedJoinsRaceTheLastSlot(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1, heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let first = Task { await join(keeper, "p1", client: "a", attempt: 1) }
        let second = Task { await join(keeper, "p2", client: "b", attempt: 2) }
        guard await gate.waitForArrivals(2, within: .seconds(10)) else { Issue.record("both resolvers are held: not reached"); return }
        gate.open()
        let outcomes = [await first.value, await second.value]
        #expect(outcomes.filter { $0 == .roomIsFull }.count == 1, "\(outcomes)")
        #expect(outcomes.filter { if case .allowed = $0 { true } else { false } }.count == 1, "\(outcomes)")
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.testPort.joinAttemptMarks().isEmpty, "a mark outlived every attempt")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// G2 (plan rev 0.5.19): the resolve link decides before it kicks. A join mapped to P but
    /// stale by G1 (P's holder joined with a newer attempt) is refused at link 1, and P's holder
    /// is kept: no leave.
    @Test("A mapped join refused at the resolve link takes no one over (G2)", arguments: paths)
    func mappedJoinRefusedAtResolveKicksNoOne(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "mapDevice"))
        #expect(await join(keeper, "P", client: "b", attempt: 5) == .allowed("P"))
        let mapped = await join(keeper, "x1", client: "m", device: "m", attempt: 1)
        let log = await keeper.currentState().log
        guard path == .flow else {
            // `.drive` has no router order in the keeper: main's adapter refuses this attempt.
            return
        }
        #expect(mapped == .other("refusedStale") && log == ["join:P:b"], "mapped \(mapped), log \(log)")
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.testPort.joinAttemptMarks().isEmpty)
    }

    /// Review's condition 4 on G2 (#1278): a newer attempt that arrives while the kicked leave
    /// is held refuses the older mapped join after its kick, on both paths (main's J2c re-checks
    /// the fence: `superseded`). P's holder leaves once, the newer attempt joins, and the refused
    /// join leaves no place or mark behind.
    @Test("A newer attempt during a mapped takeover's held leave refuses the older join after the kick, on both paths (G2, condition 4)", arguments: paths)
    func newerAttemptDuringMappedTakeoverRefusesTheCommit(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "mapDevice", heldLeave: true))
        let leaveGate = JoinFlowGates.gate("\(landID):leave")
        defer { leaveGate.open() }
        #expect(await join(keeper, "P", client: "kb", attempt: 1) == .allowed("P"))
        let older = keeper.makeJoin(
            session: PlayerSession(playerID: "x1", deviceID: "m", isVerified: true), clientID: ClientID("m"), sessionID: SessionID("m"),
            services: LandServices(), admitThroughTransport: false, routerAttempt: 2
        )
        guard await leaveGate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the kicked holder's leave is held: not reached"); return }
        let newer = keeper.makeJoin(
            session: PlayerSession(playerID: "P", isVerified: true), clientID: ClientID("n"), sessionID: SessionID("n"),
            services: LandServices(), admitThroughTransport: false, routerAttempt: 3
        )
        await newer.waitForIntake()
        leaveGate.open()
        let olderAnswer: String
        do {
            let outcome = try await older.outcome()
            olderAnswer = outcome.refusedStale ? "refusedStale" : "\(outcome.decision)"
        } catch {
            olderAnswer = "threw \(error)"
        }
        let newerAnswer = (try? await newer.outcome()).map { "\($0.decision)" } ?? "threw"
        let log = await keeper.currentState().log
        // The answer differs by path (plan rev 0.5.19, case 7g): main's J2c fence throws
        // `superseded`; the flow's commit re-runs G1 and refuses stale (#234's answer, which the
        // adapter turns into `joinDenied`). The outcome is the same.
        #expect(olderAnswer == (path == .drive ? "threw \(JoinError.superseded)" : "refusedStale"), "older \(olderAnswer)")
        #expect(newerAnswer == "\(JoinDecision.allow(playerID: PlayerID("P")))", "newer \(newerAnswer)")
        #expect(log == ["join:P:kb", "leave:P:kb", "join:P:n"], "\(log)")
        #expect(await keeper.playerCount() == 1)
        if path == .flow {
            #expect(await keeper.testPort.joinAttemptMarks().isEmpty, "a mark outlived the attempts")
            #expect(await keeper.testPort.heldJoinPlaces().isEmpty, "a place outlived the refused join")
            #expect(await keeper.joinFlowRowCountForCase() == 0)
        }
    }

    /// Review's a2: a takeover's L1 runs in the begin step's intake link, where `callOut` traps
    /// (rule 6). Nothing L1 reaches calls out: `leaveBegin` → `cancelActionJobs` →
    /// `cancelActionJob` (`validateDelivery`, `fillActionSlot`'s inline resume, the job task's
    /// cancel) and `scheduleDestroyIfNeeded` (staged only). This case runs the takeover with the
    /// old session's action job in flight, so the cancel path runs inside the link.
    @Test("A takeover whose old session has an action job in flight cancels it in the intake link without a trap (Review's a2)", arguments: paths)
    func takeoverCancelsAnActionJobWithoutATrap(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path)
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

    /// G2 (plan rev 0.5.19): a mapped takeover holds P's place across its kick (#852's rule for
    /// a returning player), so a newcomer during the held leave is refused at capacity and the
    /// mapped join is not.
    @Test("A newcomer during a mapped takeover's held leave is refused roomIsFull; the mapped join takes P (G2, #852)", arguments: paths)
    func mappedTakeoverHoldsThePlace(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1, canJoin: "mapDevice", heldLeave: true))
        let leaveGate = JoinFlowGates.gate("\(landID):leave")
        defer { leaveGate.open() }
        #expect(await join(keeper, "P", client: "kb", attempt: 1) == .allowed("P"))
        let mapped = Task { await join(keeper, "x1", client: "m", device: "m", attempt: 2) }
        guard await leaveGate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the kicked holder's leave is held: not reached"); return }
        let newcomer = await join(keeper, "z", client: "z", attempt: 3)
        leaveGate.open()
        let mappedAnswer = await mapped.value
        let log = await keeper.currentState().log
        #expect(newcomer == .roomIsFull && mappedAnswer == .allowed("P"), "newcomer \(newcomer), mapped \(mappedAnswer), log \(log)")
        #expect(log == ["join:P:kb", "leave:P:kb", "join:P:m"], "\(log)")
        if path == .flow { #expect(await keeper.testPort.heldJoinPlaces().isEmpty) }
    }

    /// Review's G3 question on #1278 (rev 0.5.19, case 7f): a join that requests X and that
    /// CanJoin maps to P, while X and P each have a live entry from another session. Main kicks
    /// only the resolved player's holder (`joinKickCheck` after `joinDecide`): P's holder leaves
    /// once, X's holder is kept.
    @Test("A join mapped from X to P takes over P's holder only and keeps X's holder (rev 0.5.19, case 7f)", arguments: paths)
    func mappedJoinTakesOverResolvedPlayerOnly(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "mapDevice"))
        #expect(await join(keeper, "x1", client: "a") == .allowed("x1"))
        #expect(await join(keeper, "P", client: "b") == .allowed("P"))
        let mapped = await join(keeper, "x1", client: "m", device: "m")
        let log = await keeper.currentState().log
        let count = await keeper.playerCount()
        let mainOutcome = mapped == .allowed("P") && log == ["join:x1:a", "join:P:b", "leave:P:b", "join:P:m"] && count == 2
        // Open on `.flow` (G3, rev 0.5.19): the intake takes over the requested X before CanJoin,
        // so X's holder leaves, and the commit then refuses `alreadyJoined` for P (G2). Moving
        // the intake's takeover is a design question against §3.1's "takeover first".
        withKnownIssue("G3: .flow's intake takes over the requested player before CanJoin maps the join", isIntermittent: false) {
            #expect(mainOutcome, "mapped \(mapped), log \(log), players \(count)")
        } when: { path == .flow }
    }

    /// Review's c1: a join cancelled while its resolvers run ends with CancellationError, inserts
    /// nobody, and leaves no row.
    @Test("A join cancelled while its resolvers run: CancellationError, nobody inserted, no row left, on both paths (Review's c1)", arguments: paths)
    func cancelledJoinLeavesNoRow(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let call = Task { await join(keeper, "p1", client: "a", attempt: 1) }
        guard await gate.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the resolver is held: not reached"); return }
        call.cancel()
        gate.open()
        #expect(await call.value == .other(String(describing: CancellationError())))
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
        #expect(await keeper.testPort.joinAttemptMarks().isEmpty, "G1's mark outlived the cancelled attempt")
    }

    /// Review's c1: a drain while a join's resolvers run refuses the join and leaves no row.
    @Test("A drain while a join's resolvers run: the join is refused, nobody inserted, no row left, on both paths (Review's c1)", arguments: paths)
    func drainedJoinLeavesNoRow(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(heldResolver: true))
        let gate = JoinFlowGates.gate(landID)
        defer { gate.open() }
        let call = Task { await join(keeper, "p1", client: "a", attempt: 1) }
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
    @Test("2: a refused host drain answers a second parked join with the land's failure; its onDrain doesn't run (.flow)", arguments: [KeeperJoinPath.flow])
    func refusedHostDrainSkipsPeerOnDrain(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(clientHeldResolver: true))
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
        // The land's failure ended it, not its `onDrain` body (MF3): no exit is a drain.
        let exits = await keeper.testPort.flowExitLog()
        #expect(!exits.contains { $0.hasSuffix(" drain") }, "an onDrain body ran: \(exits)")
        #expect(exits.contains { $0.hasSuffix(" framework(landFailed)") }, "\(exits)")
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Case 3 (plan §7.5, amended on #1278 by Review's ruling): on a tickless land, the
    /// admission notes a transport failure after it answers. `.flow` refuses the join at the
    /// mailbox re-read after the admission (#161), so OnJoin doesn't run there, and answers main's
    /// `landClosed` (#162 (6)). A differential, as #161 chose it: `.drive` runs OnJoin, and with
    /// `.admittedCompletesInTurn` answers admitted before the land fails.
    @Test("3: a tickless join whose admission notes a failure: landClosed on .flow; OnJoin and the in-turn success differ from .drive (#161)", arguments: [JoinAdmission.admitted, .admittedCompletesInTurn, .notAdmitted])
    func ticklessJoinReportFailureAfterAdmission(_ admission: JoinAdmission) async throws {
        var seen: [KeeperJoinPath: String] = [:]
        for path in Self.paths {
            let (keeper, _) = makeJoinFlowKeeper(path)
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
            #expect(await keeper.waitForFailureForTesting(), "\(path): the land failed")
            seen[path] = "\(outcome); OnJoin \(await keeper.currentState().log)"
            #expect(await keeper.joinFlowRowCountForCase() == 0)
        }
        #expect(seen[.flow] == "threw landClosed; OnJoin []", "\(seen)")
        let main = admission == .admittedCompletesInTurn ? "returned admitted true" : "threw landClosed"
        #expect(seen[.drive] == "\(main); OnJoin [\"join:p1:c1\"]", "\(seen)")
    }

    /// Case 4 (plan §7.5): a failure posted right after the batch end's mailbox read (the
    /// `flow-reply` probe runs after `answerFlowHandoffs` reads it, before the send). The join
    /// succeeds, answered once, and the failure is applied at the next boundary: the next join's
    /// step settles on it and fails the land in that step (no transport submit is sent), and that
    /// join isn't inserted. `.flow` only: `.drive` has no flow reply.
    @Test("4: a failure posted after the batch end's mailbox read: the join succeeds once; the next step applies the failure (.flow)", arguments: [KeeperJoinPath.flow])
    func postAfterBatchEndReadAppliesAtNextBoundary(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path)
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

    /// Case 6 (plan §7.5): a join refused stale at its input turn (7a's setup: check 3) answers
    /// once with `notInserted(refusedStale: true)`, records no `.join` and sends no consumed
    /// notice; the newer join's commit records and notes its own. `.flow` only: the stale
    /// refusal at an input turn is the flow's.
    @Test("6: a join refused stale at its input turn answers once, records no .join, sends no consumed notice (.flow)", arguments: [KeeperJoinPath.flow])
    func staleInputTurnRepliesOnceWithoutJoinCommit(_ path: KeeperJoinPath) async throws {
        let landID = "join-flow:\(UUID().uuidString)"
        let keeper = KeeperJoinPath.$forNewKeepers.withValue(path) {
            LandKeeper<JoinFlowState>(
                definition: makeJoinFlowDefinition(JoinFlowLandShape(canJoin: "mapX", clientHeldResolver: true)),
                initialState: JoinFlowState(), enableLiveStateHashRecording: true, autoStartLoops: false, landID: landID
            )
        }
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let port = JoinFlowReentryTransport()
        port.admission = .notAdmitted
        await keeper.setTransport(port)
        let probes = NSLock()
        nonisolated(unsafe) var replies = 0
        await keeper.setInTurnProbeForTesting { probe in
            if probe.hasPrefix("flow-reply ") { probes.withLock { replies += 1 } }
        }
        let gateA = JoinFlowGates.gate("\(landID):hA"), gateB = JoinFlowGates.gate("\(landID):hB")
        defer { gateA.open(); gateB.open() }
        let a = Task {
            try await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: "xa"), clientID: ClientID("hA"), sessionID: SessionID("hA"),
                services: LandServices(), admitThroughTransport: false
            )
        }
        guard await gateA.waitForArrivals(1, within: .seconds(10)) else { Issue.record("gateA saw 1 arrival(s): not reached"); return }
        let b = Task { await join(keeper, "P", client: "hB") }
        guard await gateB.waitForArrivals(1, within: .seconds(10)) else { Issue.record("gateB saw 1 arrival(s): not reached"); return }
        gateA.open()
        let outcomeA = try await a.value
        #expect(outcomeA.refusedStale, "A: notInserted(refusedStale: true)")
        #expect(probes.withLock { replies } == 1, "A is answered once")
        #expect(port.consumedSequences.isEmpty, "A's refusal sends no consumed notice")
        gateB.open()
        #expect(await b.value == .allowed("P"))
        await keeper.waitForRecorderSubmissionsForTesting()
        let lifecycle = await recorder.getAllFrames().flatMap(\.lifecycleEvents)
        #expect(lifecycle.count == 1, "one .join recorded, B's: \(lifecycle)")
        #expect(port.consumedSequences == lifecycle.map(\.sequence), "B's commit notes its own join")
        #expect(await keeper.currentState().log == ["join:P:hB"])
        await keeper.forceShutdown()
    }

    /// Case 5 (plan §7.5): a re-entering admission on both paths. The join is refused, OnJoin
    /// doesn't run, and the finalizer sees no OnJoin write.
    @Test("5: a re-entering admission: OnJoin doesn't run, and the finalizer sees no OnJoin write, on both paths", arguments: paths)
    func refusedAdmissionFinalizerSeesOnJoinState(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(recordsFinalize: true))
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

    /// Case 7a (plan §7.5, rev 0.5.18): an older A resolves P while a newer B that names P is
    /// still in its CanJoin resolvers: `.flow` refuses A stale (check 3, the pending names).
    /// `.flow` only here. Main's half requires router attempts: main refuses A in the adapter
    /// (`staleJoinAttempt`, only for a record that carries the router's attempt number), and
    /// until B3-2 the keeper fixture has none. Main's half is pinned through the router fixture.
    @Test("7a: an older join mapped to P while a newer join naming P resolves is refused (.flow; main's half needs router attempts)", arguments: [KeeperJoinPath.flow])
    func olderResolvesWhileNewerNamingPInFlight(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "mapX", clientHeldResolver: true))
        let gateA = JoinFlowGates.gate("\(landID):hA"), gateB = JoinFlowGates.gate("\(landID):hB")
        defer { gateA.open(); gateB.open() }
        let a = Task { await join(keeper, "xa", client: "hA") }
        guard await gateA.waitForArrivals(1, within: .seconds(10)) else { Issue.record("gateA saw 1 arrival(s): not reached"); return }
        let b = Task { await join(keeper, "P", client: "hB") }
        guard await gateB.waitForArrivals(1, within: .seconds(10)) else { Issue.record("gateB saw 1 arrival(s): not reached"); return }
        gateA.open()
        // A stale join answers CanJoin's decision but isn't inserted (`notInserted(refusedStale:)`,
        // as on main): its OnJoin never runs.
        _ = await a.value
        gateB.open()
        #expect(await b.value == .allowed("P"))
        #expect(await keeper.playerCount() == 1)
        let log = await keeper.currentState().log
        #expect(log == ["join:P:hB"], "A was inserted as P while B, newer, named it: \(log)")
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Case 7c, D55's decided refinement (a differential): a newer B maps to P, is refused at
    /// capacity and ends; then the place frees and an older A is checked for P. `.drive` admits A
    /// (B's record is gone); `.flow` refuses it, since B's issued high mark outlives B.
    @Test("7c differential: an older join checked for P after a newer one, issued P, ended: .drive admits, .flow refuses", arguments: paths)
    func olderAfterNewerIssuedAndEnded(_ path: KeeperJoinPath) async throws {
        let (keeper, landID) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1, canJoin: "mapX", clientHeldResolver: true))
        let gateA = JoinFlowGates.gate("\(landID):hA"), gateB = JoinFlowGates.gate("\(landID):hB")
        defer { gateA.open(); gateB.open() }
        #expect(await join(keeper, "p0", client: "c0") == .allowed("p0"))
        let a = Task { await join(keeper, "xa", client: "hA") }
        guard await gateA.waitForArrivals(1, within: .seconds(10)) else { Issue.record("gateA saw 1 arrival(s): not reached"); return }
        let b = Task { await join(keeper, "xb", client: "hB") }
        guard await gateB.waitForArrivals(1, within: .seconds(10)) else { Issue.record("gateB saw 1 arrival(s): not reached"); return }
        gateB.open()
        #expect(await b.value == .roomIsFull, "B is refused at capacity")
        try await keeper.leave(playerID: PlayerID("p0"), clientID: ClientID("c0"))
        gateA.open()
        // A stale join answers CanJoin's decision but isn't inserted: the insert is the outcome.
        _ = await a.value
        let inserted = await keeper.currentState().log.contains("join:P:hA")
        switch path {
        case .drive: #expect(inserted, "main: B's record is gone, so A passes")
        case .flow: #expect(!inserted, "D55: B's issued mark refuses the older A")
        }
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    /// Review's Q2, decision q954ctx (B, provisional): the flow runs CanJoin's and OnJoin's
    /// resolvers once, merged, under the requested player. Main runs CanJoin's under its temporary
    /// "_pending" ID and OnJoin's under the accepted player.
    @Test("Q2 differential: the resolvers' player ID, .drive vs .flow")
    func resolverPlayerDifferential() async throws {
        let shape = JoinFlowLandShape(canJoin: "mapped", canJoinResolver: true, onJoinResolver: true)
        let (drive, driveLand) = makeJoinFlowKeeper(.drive, shape)
        #expect(await join(drive, "p1", client: "a") == .allowed("mapped"))
        let (flow, flowLand) = makeJoinFlowKeeper(.flow, shape)
        #expect(await join(flow, "p1", client: "a") == .allowed("mapped"))
        #expect(await drive.currentState().log == ["join:mapped:a"])
        #expect(await flow.currentState().log == ["join:mapped:a"])
        #expect(JoinFlowSeen.take(driveLand).sorted() == ["canJoinResolver:_pending", "onJoinResolver:mapped"])
        #expect(JoinFlowSeen.take(flowLand).sorted() == ["canJoinResolver:p1", "onJoinResolver:p1"])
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
private func recordedSequencesWithoutOnJoin(_ path: KeeperJoinPath) async throws -> [String] {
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
    let keeper = KeeperJoinPath.$forNewKeepers.withValue(path) {
        LandKeeper<JoinFlowState>(
            definition: definition, initialState: JoinFlowState(),
            enableLiveStateHashRecording: true, autoStartLoops: false, landID: landID
        )
    }
    let recorder = try #require(await keeper.getReevaluationRecorder())
    try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"))
    for n in 1...3 {
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: String(describing: JoinFlowNumberAction.self), payload: AnyCodable(JoinFlowNumberAction(n: n))),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
    }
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
    @Test("Case 12: a land without OnJoin records the same sequences on both paths; the join takes no number")
    func noOnJoinRecordsTheSameSequences() async throws {
        let drive = try await recordedSequencesWithoutOnJoin(.drive)
        let flow = try await recordedSequencesWithoutOnJoin(.flow)
        #expect(drive == ["action:0", "action:2", "action:4", "event:1", "event:3", "event:5"])
        #expect(flow == drive)
    }
}

/// A tick land without OnJoin, with the number action (case 12's order cases). Its CanJoin reads
/// the state in the join's input turn: p2 is allowed only after action 1 applied, every other
/// player only before it, so a join's place among the tick's items shows in its answer.
/// The player a harness join was allowed as, nil when denied.
private func allowedPlayer(_ decision: JoinDecision) -> String? {
    if case let .allow(player) = decision { return player.rawValue }
    return nil
}

private func makeNoOnJoinTickDefinition() -> LandDefinition<JoinFlowState> {
    Land("join-flow-no-onjoin-tick", using: JoinFlowState.self) {
        ServerEvents { Register(JoinFlowNumberEvent.self) }
        Rules {
            CanJoin { state, session, _ in
                let afterAction = state.log.contains("action:1")
                return (session.playerID == "p2") == afterAction ? .allow(playerID: PlayerID(session.playerID)) : .deny(reason: "out of order")
            }
            HandleAction(JoinFlowNumberAction.self) { state, action, _ in
                state.log.append("action:\(action.n)")
                return JoinFlowNumberAck(n: action.n)
            }
        }
        Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
    }
}

/// The case-12 tick land on the `.flow` path, driven through the keeper's harness: a join begun
/// there has reached the keeper once the next settle returns, so two begins with a settle
/// between them arrive in that order.
private func makeNoOnJoinTickHarness() async throws -> KeeperTestHarness<JoinFlowState> {
    try await KeeperJoinPath.$forNewKeepers.withValue(.flow) {
        try await KeeperTestHarness(makeNoOnJoinTickDefinition(), initialState: JoinFlowState(),
                                    landID: "join-flow-no-onjoin-tick:\(UUID().uuidString)")
    }
}

extension KeeperJoinFlowTests {
    /// Review on #1278 (3): unnumbered join items keep append order among a tick's items. p1's
    /// join, an action, then p2's join, all appended before one tick. The land's CanJoin reads
    /// the state in the join's input turn and admits p1 only before action 1 and p2 only after
    /// it, so both are admitted only in that order.
    /// `.flow` only: on `.drive` a join has no pending item (CanJoin and the insert run at the
    /// `.join` step, before the tick), so it has no place among the tick's items; case 12's parity
    /// half is `noOnJoinRecordsTheSameSequences`.
    @Test("Case 12: two joins without OnJoin, appended around an action in one tick, step in append order")
    func unnumberedJoinsStepInAppendOrder() async throws {
        let land = try await makeNoOnJoinTickHarness()
        #expect(allowedPlayer(try await land.join("p0", client: "c0")) == "p0")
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
        #expect(allowedPlayer(try await land.reply(of: p1)) == "p1", "p1's join ran after the action")
        #expect(allowedPlayer(try await land.reply(of: p2)) == "p2", "p2's join ran before the action")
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
    /// The join flow's rows in the keeper's flow reads (Review's c1): 0 on a `.drive` keeper.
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
        let keeper = KeeperJoinPath.$forNewKeepers.withValue(.flow) {
            LandKeeper<JoinFlowState>(
                definition: tick ? makeNoOnJoinTickDefinition() : makeJoinFlowDefinition(JoinFlowLandShape()),
                initialState: JoinFlowState(), autoStartLoops: false, landID: "join-flow-fb:\(UUID().uuidString)"
            )
        }
        let port = keeper.testPort
        func answer(_ failed: Bool, _ label: String?, _ phase: FlowPlace.Phase) -> String {
            port.joinLandEndAnswer(failed: failed, at: label, phase).map { "\(type(of: $0)).\($0)" } ?? "passed through"
        }
        let shuttingDown = "JoinError.landShuttingDown"
        // Resolvers in flight (J4; `drainStartClearsWhileOnJoinIsHeld`), either cause.
        #expect(answer(true, "resolve", .worker) == shuttingDown)
        #expect(answer(false, "resolve", .worker) == shuttingDown)
        // A takeover wait (W5 #943, J2c's kick), and the other links.
        for label in ["intake", "takeover", "resolvedTakeover"] {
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
