// The keeper's join as a flow (#954 step 5b-2b, chain-api plan §3.1 and §7.5), the only join
// path of a live keeper since 5c. This file holds the join attempts' records the flow's links
// read.

import Foundation
import SwiftStateTurns

extension KeeperBehavior {
    /// Declares the join flow, the only join path of a core (#954 5c). Called with the behavior's
    /// store and reads set (plan rev 0.5.8): the link bodies capture this copy.
    mutating func declareJoinFlow() {
        let index = flowDefinitions.count
        joinFlowIndex = index
        flowDefinitions.append(KeeperModel.joinFlowDefinition(self))
        joinLandEndAnswers = KeeperJoinLandEndAnswers(flowDefinitions[index], isTickless: isTickless)
    }
}

/// One join attempt of the flow, from its intake to its end (#954 5b-2b): the player it named.
/// Removed by the instance's end (`flowReleaseAcquired`).
@PlainData
struct KeeperJoinAttempt: Sendable {
    /// The player the session asked for, and the one it joins as (#1309).
    let requested: PlayerID
    /// The joining session, which a keeper leave of that session matches (F-a).
    let sessionID: SessionID
    /// F-a (Review on #1278): a keeper leave of this session came while the attempt was in
    /// flight. Main inserts before OnJoin's resolvers, so such a leave removes the entry and the
    /// join is superseded; here there is no entry yet, so the resolve and commit links read this.
    var sessionLeft: Bool = false
    /// The returning player's place (`rejoinReservations`), held from intake to the insert or the
    /// attempt's end when its entry was taken over or its leave is in flight (#852).
    var place: Epoch?
    /// The router's attempt number this attempt carries (#548), compared by a later intake.
    var routerAttempt: UInt64?
}

// MARK: - The flow's values

/// The join flow's call (#954 5b-2b): the plain part of `KeeperJoinCall`. The call's references
/// (its services, the insert's mark) are in `KeeperFlowReads`' row for `attempt`, and its cancel
/// is its caller's flag there.
@PlainData
struct KeeperJoinFlowCall: FlowValue {
    /// The attempt's number, taken by the `.join` step that begins the flow: the key of its
    /// record (`joinAttempts`), of its row (`KeeperFlowReads`) and of its release.
    let attempt: UInt64
    let requested: PlayerID
    let deviceID: String?
    let isGuest: Bool
    let metadata: [String: String]
    let isVerified: Bool
    let clientID: ClientID
    let sessionID: SessionID
    let admitThroughTransport: Bool
    /// The router's attempt number (`KeeperJoinCall.routerAttempt`), nil when none (#548).
    let routerAttempt: UInt64?
    /// The adapter's name of the attempt (`KeeperJoinCall.attemptID`).
    let attemptID: KeeperAttemptID?

    init(attempt: UInt64, _ call: KeeperJoinCall) {
        self.attempt = attempt
        self.requested = PlayerID(call.session.playerID)
        self.deviceID = call.session.deviceID
        self.isGuest = call.session.isGuest
        self.metadata = call.session.metadata
        self.isVerified = call.session.isVerified
        self.clientID = call.clientID
        self.sessionID = call.sessionID
        self.admitThroughTransport = call.admitThroughTransport
        self.routerAttempt = call.routerAttempt
        self.attemptID = call.attemptID
    }

    /// The session CanJoin is given, as the call carried it.
    var session: PlayerSession {
        PlayerSession(playerID: requested.rawValue, deviceID: deviceID, isGuest: isGuest, metadata: metadata, isVerified: isVerified)
    }
}

/// What intake admitted: the call, and the one leave of the requested player the takeover gate
/// waits for (one in flight, or the one intake started).
@PlainData
struct KeeperJoinAdmitted: FlowValue {
    let call: KeeperJoinFlowCall
    let leave: Epoch?
}

/// The resolve link's ask: plain. Its resolvers' contexts wait in `KeeperFlowReads` under the
/// caller, built in the turn and taken by the worker (the stated exception to §7.4 item 4).
@PlainData
struct KeeperJoinResolveAsk: FlowValue {
    let admitted: KeeperJoinAdmitted
}

/// The merged resolvers' outputs (CanJoin's and OnJoin's, one run), with what intake admitted.
@PlainData
struct KeeperJoinResolved: FlowValue {
    let admitted: KeeperJoinAdmitted
    let outputs: [String: HeldResolverOutput]
}

/// The resolve link's result: CanJoin allowed the requested player.
@PlainData
struct KeeperJoinDecidedValue: FlowValue {
    let admitted: KeeperJoinAdmitted
    let player: PlayerID
    let outputs: [String: HeldResolverOutput]
}

/// A join the commit inserted: what the host's drain admits and runs OnJoin with.
@PlainData
struct KeeperJoinCommitted: Sendable {
    let player: PlayerID
    let entryGeneration: Epoch
    let call: KeeperJoinFlowCall
    let outputs: [String: HeldResolverOutput]
    /// The land has an OnJoin to run for this entry (and isn't a re-evaluation keeper).
    let runsOnJoin: Bool
}

/// The join flow's answer: its commit's, or a refusal that main answers as a value.
@PlainData
enum KeeperJoinFlowAnswer: KeeperFlowAnswer {
    /// Inserted; `admitted` is the host drain's admission (false until it ran).
    case committed(KeeperJoinCommitted, admitted: Bool)
    /// CanJoin denied it.
    case denied(reason: String?)
    /// Refused as stale for `player` (plan §7.5's checks 2–4): main's `refusedStale`.
    case stale(player: PlayerID)

    var keeperReply: KeeperReply {
        switch self {
        case let .committed(committed, admitted):
            .join(.success(.inserted(entryGeneration: committed.entryGeneration, admitted: admitted)))
        case let .denied(reason):
            .join(.success(.notInserted(.deny(reason: reason))))
        case .stale:
            .join(.success(.notInserted(.allow, refusedStale: true)))
        }
    }
}

/// #1278 F-b (Review's (ii), then (2)): the join's answer when the land's end ended its
/// instance, as main answers a join at the same place. The engine's framework answer carries
/// the place (`FlowPlace`: the link, and what the instance waited for there); the keeper
/// resolves the link indices from the definition's labels once, and a moved or renamed link
/// fails the build of this table.
struct KeeperJoinLandEndAnswers: Sendable {
    /// The links whose `.inputTurn` result waits in the land's pending inputs.
    private let inputTurnLinks: Set<Int>
    private let isTickless: Bool
    /// The labelled links' indices, for the table's tests.
    let links: [String: Int]

    init(_ definition: FlowDefinition<KeeperModel>, isTickless: Bool) {
        func index(_ label: String) -> Int {
            guard let i = definition.links.firstIndex(where: { $0.label == label }) else {
                preconditionFailure("#1278 F-b: the join flow has no link \(label)")
            }
            return i
        }
        // Every link this table names a place in, checked once.
        links = Dictionary(uniqueKeysWithValues: ["initialization", "intake", "takeover", "resolve", "commit"].map { ($0, index($0)) })
        inputTurnLinks = [index("resolve"), index("commit")]
        self.isTickless = isTickless
    }

    /// Main's answer for `error`, or nil when it isn't the land's end.
    func answer(_ error: FlowError) -> (any Error)? {
        let place: FlowPlace?
        let failed: Bool
        switch error {
        case let .landFailed(_, at): place = at; failed = true
        case let .landClosed(at): place = at; failed = false
        default: return nil
        }
        if let place, place.phase == .pendingInputTurn, inputTurnLinks.contains(place.link) {
            // The join's input waits in the pending inputs when the land ends. Dropped as the
            // land closes, main fails the waiter `LandInputRejection.landClosed` on any land
            // (`dropPendingInputs`, LandKeeper.swift:5858-5866; case 12's ruling). On a failed
            // land the answer is by cause (case 3's ruling on #1278): tickless `landClosed`,
            // tick `landShuttingDown`.
            if !failed || isTickless { return LandInputRejection.landClosed }
            return JoinError.landShuttingDown
        }
        // Everywhere else main tells the join the land shuts down: a takeover wait (the
        // kick's leave, W5 #943), resolvers in flight, intake, and a begin on a land that
        // already ended (`ensureInitialized`).
        return JoinError.landShuttingDown
    }
}

/// A refusal a link raises that the flow answers as a value (`onFailure` maps it).
enum KeeperJoinFlowRefusal: Error, Sendable {
    case denied(reason: String?)
    case stale(player: PlayerID)
}

/// What intake found for the requested player.
enum KeeperJoinIntakePlan: Sendable {
    /// No entry and no leave in flight.
    case fresh
    /// A leave of the player is in flight: the gate waits for it.
    case awaitLeave(Epoch)
    /// A live entry: intake starts its leave (L1) and the gate waits for it.
    case takeOver(clientID: ClientID, sessionID: SessionID?, generation: Epoch)
}

/// A takeover's leave that intake started (L1, on the frame's side): the `.join` step drives
/// its OnLeave and retires the old session after the engine's entry returns, since a link body
/// has no `Turn` and makes no port call (handler-principles rule 6; plan §7.5).
struct KeeperJoinTakeover: Sendable {
    let request: KeeperLeaveRequest
    let player: PlayerID
    let oldSessionID: SessionID?
    let joiningSessionID: SessionID
    let generation: Epoch
}

/// The resolvers' inputs a resolve link's `prepare` parks for its worker: built in the turn
/// from the frame's side, as `joinBegin` and `onJoinResolverRequest` build them (Review on
/// 5b-2b-1, Q1).
struct KeeperJoinResolverInputs: Sendable {
    let resolverContext: ResolverContext
    let landContext: LandContext
    let counter: LandAbandonmentCounter
}

/// The call's non-plain parts, under its attempt number in `KeeperFlowReads` (Review on 5b-2b-1,
/// c1–c3).
struct KeeperJoinCallRow: Sendable {
    /// The join's caller, whose cancel flag goes with the row; nil for a mailed join.
    let caller: InputID?
    let services: LandServices
    let inserted: (@Sendable () -> Void)?
    /// An attached harness's mark that the join's reply is fixed (#1154 D3, P8): called in the
    /// step whose end prunes this row, once.
    var replied: (@Sendable () -> Void)? = nil
    var resolverInputs: KeeperJoinResolverInputs?
    /// The join ended (its attempt has no record) while its merged run was launched but hadn't
    /// taken `resolverInputs`: the row stays until that take, which then answers `.ended`.
    var endedBeforeTake = false
}

/// The worker's take of a join's parked resolver inputs (`takeResolverInputs`).
enum KeeperJoinResolverInputsTake {
    case inputs(KeeperJoinResolverInputs)
    /// The join ended between its request and the run's start, a newer login's supersede at
    /// intake for one: its run runs no resolver.
    case ended
    /// No row and no parked inputs: the resolve link requested before its prepare parked them.
    case missing
}

extension KeeperFlowReads {
    /// Registers the join's row and its caller's flag, before its begin.
    func registerJoin(_ attempt: UInt64, _ row: KeeperJoinCallRow, cancelled: @escaping @Sendable () -> Bool) {
        if let caller = row.caller { setCallerFlag(caller, cancelled) }
        withJoinRows { $0[attempt] = row }
    }

    /// The row of `attempt`, for a link body through the frame (`KeeperFlowFrame.joinRow`).
    func joinRow(_ attempt: UInt64) -> KeeperJoinCallRow? {
        withJoinRows { $0[attempt] }
    }

    func parkResolverInputs(_ attempt: UInt64, _ inputs: KeeperJoinResolverInputs) {
        withJoinRows { $0[attempt]?.resolverInputs = inputs }
    }

    /// The worker's take: once, removing them. A row its join's end kept for this take
    /// (`endedBeforeTake`) goes with it.
    func takeResolverInputs(_ attempt: UInt64) -> KeeperJoinResolverInputsTake {
        withJoinRows { rows in
            // A draining land drops every row at its prune, kept ones too: nothing waits there.
            // The flag is read here, under the rows' lock, after the row was found missing: read
            // before the lock, a drain could set it and prune the row in between, and the take
            // would report `.missing` (a trap) for a row the drain removed. A prune removes a row
            // with parked inputs only after it read the flag set (`pruneJoinRows`), and the flag
            // never clears, so once that removal is visible under this lock the flag reads set
            // here too (check-then-act under one lock).
            guard let row = rows[attempt] else { return drainFlag.isSet ? .ended : .missing }
            if row.endedBeforeTake {
                rows[attempt] = nil
                return .ended
            }
            rows[attempt]?.resolverInputs = nil
            return row.resolverInputs.map { .inputs($0) } ?? .missing
        }
    }

    /// The one end hook (c1): drops every row whose attempt has no record left, with its caller's
    /// flag. Run at the end of each step of a flow-path keeper. Returns how many joins ended: one
    /// row per join, registered at its begin, pruned once. A row whose launched run hasn't taken
    /// its parked inputs yet is marked instead (`endedBeforeTake`), and the take removes it: the
    /// run's task starts after the step that requested it, and a later step can end the join
    /// first (a newer login's supersede at intake).
    @discardableResult
    func pruneJoinRows(live: (UInt64) -> Bool) -> Int {
        // Once the land drains, a kept row goes too: the drain answers the join, and a run that
        // starts later finds no row and the drain flag set (`takeResolverInputs`).
        let ending = drainFlag.isSet
        let ended: [(InputID?, (@Sendable () -> Void)?)] = withJoinRows { rows in
            if ending {
                for (attempt, row) in rows where row.endedBeforeTake { rows[attempt] = nil }
            }
            let ended = rows.filter { !$0.value.endedBeforeTake && !live($0.key) }.sorted { $0.key < $1.key }
            for (attempt, _) in ended {
                if !ending, rows[attempt]?.resolverInputs != nil {
                    rows[attempt]?.endedBeforeTake = true
                } else {
                    rows[attempt] = nil
                }
            }
            return ended.map { ($0.value.caller, $0.value.replied) }
        }
        for (caller, replied) in ended {
            if let caller { setCallerFlag(caller, nil) }
            // In the step that answered the join, outside the rows' lock.
            replied?()
        }
        return ended.count
    }

    var joinRowCount: Int { withJoinRows { $0.count } }
}

extension KeeperFlowFrame {
    /// The side and the flow's staging together, for a segment function that takes both
    /// (`leaveBegin`): two stored projections, not the computed `side` beside `outputs`, which
    /// overlap on the whole frame (plan §7.5, fact 1).
    mutating func withSideAndOutputs<R>(_ body: (inout KeeperTurnSide, inout TurnOutputs) -> R) -> R {
        body(&held!, &outputs)
    }

    /// A link body's read of its join's row (c3): through the frame, so only a body the engine
    /// lent the frame reaches it.
    func joinRow(_ attempt: UInt64, _ behavior: KeeperBehavior) -> KeeperJoinCallRow? {
        behavior.flowReads?.joinRow(attempt)
    }
}

// MARK: - The definition

extension KeeperModel {
    /// The join flow's name, which `conversationAnswer(token:flow:_:)` reads (#1767).
    static let joinFlowName = "join"

    /// The join flow (plan §3.1, §7.5 rev 0.5.18): intake, the takeover gate, resolve (the merged
    /// resolvers and CanJoin, in the join's input turn), then the commit (the
    /// capacity checks and the insert). The commit's answer goes to the host, whose drain admits
    /// the session and runs OnJoin in the same step (`repliesThroughHost`).
    static func joinFlowDefinition(_ behavior: KeeperBehavior) -> FlowDefinition<KeeperModel> {
        flow(joinFlowName, call: KeeperJoinFlowCall.self)
            // Intake waits for the initialization (#546 1b-2). A call has waited in the facade
            // already, so its gate opens in the begin's step and intake runs there. A mailed join
            // parks here; its key is released once the initialization ended, in arrival order. A
            // failed one starts the drain in that step, so the join ends in `onDrain`.
            .gate("initialization", yields: KeeperJoinFlowCall.self, maxRuns: 2) { m, _, call, _ in
                m.didInitialize ? .open(call) : .wait(.initialized)
            }
            .validate("intake", yields: KeeperJoinAdmitted.self,
                      supersedes: { gated in FlowScope("player:\(gated.value.requested.rawValue)") },
                      acquires: "reservation") { m, _, gated -> FlowVerdict<KeeperJoinIntakePlan> in
                m.joinIntake(behavior, gated.value)
            } apply: { m, frame, gated, plan in
                m.joinIntakeApply(behavior, &frame, gated.value, plan)
            }
            .gate("takeover", yields: KeeperJoinAdmitted.self, maxRuns: 2) { m, _, admitted, _ in
                // The one leave intake named: its end, applied or dropped (the window marker ends
                // on both, `endLeaveInFlight`).
                if let leave = admitted.leave, m.membership.leavesInFlight[admitted.call.requested] == leave {
                    return .wait(.leaveEnd(admitted.call.requested, generation: leave))
                }
                return .open(admitted)
            }
            // Without a resolver in CanJoin or OnJoin there is nothing to ask (#1424): the link keeps
            // its input turn, and the request, its worker's hop and the parked inputs are skipped.
            .prepare("resolve", resolving: KeeperJoinResolved.self, yields: KeeperJoinDecidedValue.self,
                     resolvedInTurn: { _, gated in KeeperModel.joinResolvedWithoutResolvers(behavior, gated.value) },
                     runsIn: .inputTurn) { m, frame, gated in
                m.joinParkResolverInputs(behavior, frame, gated.value)
                return KeeperJoinResolveAsk(admitted: gated.value)
            } run: { ask, worker in
                try await KeeperModel.joinRunResolvers(ask, worker.behavior)
            } validate: { m, frame, resolved -> FlowVerdict<PlayerID> in
                m.joinResolveVerdict(behavior, frame, resolved)
            } apply: { _, _, resolved, player in
                KeeperJoinDecidedValue(admitted: resolved.admitted, player: player, outputs: resolved.outputs)
            }
            .validate("commit", yields: KeeperJoinFlowAnswer.self, commits: .cancelContract) { m, frame, decided -> FlowVerdict<Void> in
                m.joinCommitVerdict(behavior, frame, decided)
            } apply: { m, frame, decided, _ in
                .committed(m.joinInsertFlow(behavior, &frame, decided), admitted: false)
            }
            .onDrain { _, _ in .refused(JoinError.landShuttingDown) }
            .onSuperseded { _, _ in .refused(JoinError.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in
                switch error {
                case let KeeperJoinFlowRefusal.denied(reason): .done(.denied(reason: reason))
                case let KeeperJoinFlowRefusal.stale(player): .done(.stale(player: player))
                default: .refused(error)
                }
            }
            .acquires("reservation")
            .repliesThroughHost()
            .end().definition
    }

    /// Intake's check (in the begin's step, or in the flow's own once the initialization ended): the requested player's identity rule, then
    /// what the takeover gate waits for.
    func joinIntake(_ behavior: KeeperBehavior, _ call: KeeperJoinFlowCall) -> FlowVerdict<KeeperJoinIntakePlan> {
        if refusesUnverifiedFlowJoin(behavior, call, of: call.requested) { return .refuse(JoinError.alreadyJoined) }
        // #548: a router attempt older than the one that holds the player's entry, or than one of
        // the player's attempts in flight, is stale. Without it, an older attempt whose intake
        // came late (held before the keeper, on another session) takes over the newer entry.
        if isOlderThanPlayersRouterAttempts(call) { return .refuse(KeeperJoinFlowRefusal.stale(player: call.requested)) }
        if let leaving = membership.leavesInFlight[call.requested] { return .accept(.awaitLeave(leaving)) }
        // A second join of the session that already owns the player's live entry isn't a
        // takeover: there is no other session to retire (the kick saves that other session's
        // progress before this one loads). It is refused, as the router refuses a bound
        // session's second join (`joinAlreadyJoined`), whatever CanJoin would say (#1188).
        if let entry = players[call.requested], entry.lastSessionID == call.sessionID {
            return .refuse(JoinError.alreadyJoined)
        }
        if let entry = players[call.requested], let clientID = entry.clientID {
            return .accept(.takeOver(clientID: clientID, sessionID: entry.lastSessionID, generation: entry.generation))
        }
        return .accept(.fresh)
    }

    /// Intake's write: the attempt's record and reservation, the place a returning player keeps,
    /// and a live entry's leave (L1, on the frame's side; the step intake runs in drives the rest).
    mutating func joinIntakeApply(_ behavior: KeeperBehavior, _ frame: inout KeeperFlowFrame, _ call: KeeperJoinFlowCall, _ plan: KeeperJoinIntakePlan) -> KeeperJoinAdmitted {
        let player = call.requested
        var leave: Epoch?
        var holdsPlace = false
        switch plan {
        case .fresh:
            break
        case let .awaitLeave(leaving):
            leave = leaving
            holdsPlace = true
        case let .takeOver(clientID, sessionID, generation):
            behavior.logger.info("Duplicate playerID login detected: \(player.rawValue), taking over from client: \(clientID.rawValue)")
            let request = frame.withSideAndOutputs { side, outputs in
                leaveBegin(behavior, &side, &outputs, playerID: player, clientID: clientID, sessionID: sessionID, entryGeneration: generation)
            }
            frame.side.joinTakeovers.append(KeeperJoinTakeover(request: request, player: player, oldSessionID: sessionID, joiningSessionID: call.sessionID, generation: generation))
            // #1414: the takeover's leave is begun, and filed for the step's host to drive
            // (`joinFlowDriveTakeovers`).
            frame.side.probe?("join-takeover-intake")
            leave = membership.leavesInFlight[player]
            holdsPlace = true
        }
        membership.beginAttempt(call.attempt, requested: player, sessionID: call.sessionID, holdsPlace: holdsPlace, routerAttempt: call.routerAttempt)
        return KeeperJoinAdmitted(call: call, leave: leave)
    }

    /// The attempts still waiting at the initialization's gate (#546 1b-2): their instances carry
    /// the call, and their records (`joinAttempts`) come with intake.
    var joinsAwaitingIntake: Set<UInt64> {
        Set(flows.records.values.compactMap { ($0.value as? KeeperJoinFlowCall)?.attempt })
    }

    /// Whether `call` carries a router attempt number older than the player's entry's or an
    /// in-flight attempt's (#548). A call without a number (a direct join) is never older; an
    /// entry or attempt without one doesn't make a numbered call older.
    func isOlderThanPlayersRouterAttempts(_ call: KeeperJoinFlowCall) -> Bool {
        guard let mine = call.routerAttempt else { return false }
        if let theirs = players[call.requested]?.routerAttempt, theirs > mine { return true }
        return membership.joinAttempts.contains { key, attempt in
            key != call.attempt && attempt.requested == call.requested && (attempt.routerAttempt.map { $0 > mine } ?? false)
        }
    }

    /// The flow's identity rule (#1097 step 6, §4.7.3): an unverified session, on a land that
    /// didn't opt in, doesn't take a player that has an entry or another attempt in flight.
    func refusesUnverifiedFlowJoin(_ behavior: KeeperBehavior, _ call: KeeperJoinFlowCall, of player: PlayerID) -> Bool {
        guard !call.isVerified, !behavior.ops.config.unverifiedTakeover else { return false }
        return players[player] != nil
            || membership.joinAttempts.contains { $0.key != call.attempt && $0.value.requested == player }
    }

    /// The resolve link's resolved value when CanJoin and OnJoin declare no resolver (#1424), read
    /// from the behavior's fixed fields and the carried value alone, so replay makes the same decision.
    static func joinResolvedWithoutResolvers(_ behavior: KeeperBehavior, _ admitted: KeeperJoinAdmitted) -> KeeperJoinResolved? {
        guard behavior.ops.canJoinResolverExecutors.isEmpty, behavior.ops.onJoinResolverExecutors.isEmpty else { return nil }
        return KeeperJoinResolved(admitted: admitted, outputs: [:])
    }

    /// The resolve link's `prepare`: the merged resolvers' contexts, built read-only from the
    /// frame's side as main builds them, parked for the worker (Review's Q1). One context, under
    /// the requested player and the call's services, reading no entry of that player (#1309,
    /// main's `canJoinContext`: a returning player's old entry lends nothing to the join).
    func joinParkResolverInputs(_ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ admitted: KeeperJoinAdmitted) {
        let call = admitted.call
        guard let reads = behavior.flowReads, let row = reads.joinRow(call.attempt) else { return }
        let side = frame.side
        let ctx = makeContext(behavior, side, playerID: call.requested, clientID: call.clientID, sessionID: call.sessionID,
                              servicesOverride: row.services, deviceID: call.deviceID, isGuest: call.isGuest, metadata: call.metadata,
                              readsEntry: false)
        let resolverContext = ResolverContext(landContext: ctx, actionPayload: nil, eventPayload: nil, currentState: state)
        reads.parkResolverInputs(call.attempt, KeeperJoinResolverInputs(resolverContext: resolverContext, landContext: ctx, counter: side.sharedAbandonmentCounter))
    }

    /// CanJoin's and OnJoin's resolvers, merged by name (one run per type), in the worker.
    static func joinRunResolvers(_ ask: KeeperJoinResolveAsk, _ behavior: KeeperBehavior) async throws -> KeeperJoinResolved {
        var seen: Set<String> = []
        let executors = (behavior.ops.canJoinResolverExecutors + behavior.ops.onJoinResolverExecutors).filter { seen.insert($0.resolverName).inserted }
        // The take comes first, with or without resolvers: it ends the row's parked inputs, and
        // a row a join's end kept for it (`pruneJoinRows`) goes only with it.
        let inputs: KeeperJoinResolverInputs
        switch behavior.flowReads?.takeResolverInputs(ask.admitted.call.attempt) ?? .missing {
        case let .inputs(parked):
            inputs = parked
        case .ended:
            // The join ended before this run started: nothing waits for its result.
            throw CancellationError()
        case .missing:
            preconditionFailure("#954: the resolve link's prepare parks its resolvers' inputs before its request")
        }
        guard !executors.isEmpty else { return KeeperJoinResolved(admitted: ask.admitted, outputs: [:]) }
        let ctx = try await ResolverExecutor.executeResolvers(
            executors: executors,
            resolverContext: inputs.resolverContext,
            landContext: inputs.landContext,
            // F-d: counted in the phase main would be in when abandoned (CanJoin's while one of
            // its resolvers still runs); the deadline is the group's, CanJoin's.
            abandonment: ResolverAbandonment(kind: .canJoin, counter: inputs.counter, metrics: ResolverDeadline.metrics,
                                             canJoinNames: Set(behavior.ops.canJoinResolverExecutors.map(\.resolverName)))
        )
        return KeeperJoinResolved(admitted: ask.admitted, outputs: ctx.getAllResolverOutputs())
    }

    /// The resolve link's `validate` (plan §7.5 item 1, link 1): CanJoin, then stale check 4
    /// (the system player) for the requested player, the one the join joins as (#1309). Check 1
    /// (the session ended, the caller cancelled) is the caller's flag, which the engine reads at
    /// each seam before the commit, this link's and the commit's included.
    ///
    /// The plan's other stale checks went in #954 F2. Checks 2 and 3, D55's issue refusal and
    /// G1's mark refused an older attempt that CanJoin mapped onto a player a newer attempt had
    /// requested; since #1309 an attempt joins as the player it requested, and a newer intake
    /// for that player supersedes every older live instance (the intake's `player:<requested>`
    /// scope) before this link reads them. G1's entry check refused an older routed attempt
    /// whose newer attempt had joined; the takeover intake removes that entry before this link
    /// runs, so the check had nothing left to read (a mutant that deleted it kept every row
    /// green). An older routed attempt whose newer attempt joined and left is now admitted, as
    /// any join of a still-connected client is; the adapter's `staleJoinAttempt`, in membership
    /// queue order, stays the guard against an attempt the router superseded.
    func joinResolveVerdict(_ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ resolved: KeeperJoinResolved) -> FlowVerdict<PlayerID> {
        let call = resolved.admitted.call
        // F-a: the session left while the resolvers ran (main: the leave removed the entry).
        if membership.joinAttempts[call.attempt]?.sessionLeft == true { return .refuse(JoinError.superseded) }
        var decision: JoinDecision = .allow
        if let canJoin = behavior.ops.canJoin, let row = frame.joinRow(call.attempt, behavior) {
            let side = frame.side
            // Main's `canJoinContext`: the requested player, no entry read (#1309).
            let ctx = makeContext(behavior, side, playerID: call.requested, clientID: call.clientID, sessionID: call.sessionID,
                                  servicesOverride: row.services, resolverOutputs: resolved.outputs, readsEntry: false)
            let (scoped, scope) = side.openStepScope(ctx, random: detachedRandom(behavior), droppingInto: side.sharedReadOnlyHandlerOutputsDropped)
            defer { scope.close() }
            do {
                decision = try canJoin.decide(state, call.session, scoped)
            } catch {
                return .refuse(error)
            }
        }
        if case let .deny(reason) = decision { return .refuse(KeeperJoinFlowRefusal.denied(reason: reason)) }
        let player = call.requested
        // Check 4: no member is the system player (#1062).
        if player == behavior.config.systemPlayerID { return .refuse(KeeperJoinFlowRefusal.stale(player: player)) }
        return .accept(player)
    }

    /// The commit's `validate` (link 2): the drain, the identity rule and the slot on the
    /// player, then the player limit. No wait and no port call: the insert follows in this segment.
    func joinCommitVerdict(_ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ decided: KeeperJoinDecidedValue) -> FlowVerdict<Void> {
        let player = decided.player
        let call = decided.admitted.call
        if frame.side.isDraining { return .refuse(JoinError.landShuttingDown) }
        // F-a: the session left during the takeover wait.
        if membership.joinAttempts[call.attempt]?.sessionLeft == true { return .refuse(JoinError.superseded) }
        if refusesUnverifiedFlowJoin(behavior, call, of: player) { return .refuse(JoinError.alreadyJoined) }
        // The accepted player's slot (plan §3.1): an entry or a leave in flight refuses; the flow
        // starts no takeover inside the turn.
        if players[player] != nil || membership.leavesInFlight[player] != nil { return .refuse(JoinError.alreadyJoined) }
        if let maxPlayers = behavior.ops.config.maxPlayers {
            let returning = membership.joinAttempts[call.attempt]?.place != nil
            if !returning {
                let reservedPlaces = membership.rejoinReservations.reduce(0) { $0 + ($1.value.isEmpty || players[$1.key] != nil ? 0 : 1) }
                let count = players.count + reservedPlaces
                if count >= maxPlayers {
                    behavior.logger.info("Join rejected: room is full", metadata: [
                        "currentPlayers": .stringConvertible(count),
                        "maxPlayers": .stringConvertible(maxPlayers),
                    ])
                    return .refuse(JoinError.roomIsFull)
                }
            }
        }
        return .accept(())
    }

    /// The commit's `apply`: the insert, with the entry's services and the caller's commit
    /// mark. No OnJoin here: the host's drain runs it after the admission.
    mutating func joinInsertFlow(_ behavior: KeeperBehavior, _ frame: inout KeeperFlowFrame, _ decided: KeeperJoinDecidedValue) -> KeeperJoinCommitted {
        let call = decided.admitted.call
        let player = decided.player
        let row = frame.joinRow(call.attempt, behavior)
        var entry = KeeperPlayerEntry(deviceID: call.deviceID, isGuest: call.isGuest, metadata: call.metadata)
        entry.routerAttempt = call.routerAttempt
        entry.attemptID = call.attemptID
        entry.clientID = call.clientID
        entry.lastSessionID = call.sessionID
        let generation = entryGenerations.next()
        entry.generation = generation
        players[player] = entry
        frame.side.playerServices[player] = (generation: generation, services: row?.services ?? LandServices())
        row?.inserted?()
        membership.releasePlace(call.attempt)
        frame.side.cancelDestroy()
        let runsOnJoin = behavior.ops.onJoin != nil && behavior.config.mode != .reevaluation
        return KeeperJoinCommitted(player: player, entryGeneration: generation, call: call, outputs: decided.outputs, runsOnJoin: runsOnJoin)
    }
}

// MARK: - The host's drain

/// A call out of the keeper that flushes nothing and reports a re-entry instead of applying it
/// (plan §7.5 item 0): the sentinel has posted the failure to the mailbox, and `applyInputs`
/// applies it after it removes the batch's consumed prefix.
enum KeeperReportedCall<Answer> {
    case answered(Answer)
    case reentered
}

/// What one join handoff's drain did (plan §7.5 items 4–6).
enum KeeperJoinDrainEnd {
    /// The handoff to answer: a committed join with its admission, or the refusal as it came.
    case answer(FlowHandoff)
    /// The admission or OnJoin found the land failing: the caller gets `landShuttingDown` (a
    /// mailbox failure on a tickless land: `landClosed`, as main), and the batch ends at this
    /// item with the land's failure applied after its prefix.
    case refused(FlowHandoff)
}

extension KeeperModel {
    /// `callOut` without the flush (item 0): nothing staged is released before the mailbox is
    /// read again, and a re-entry is reported, not applied.
    mutating func callOutReporting<Answer>(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ call: (KeeperModel, KeeperTurnSide) -> Answer) -> KeeperReportedCall<Answer> {
        precondition(!flowFrameLent, "#954 rule 6 (handler-principles.md): callOutReporting from a flow link body")
        let before = behavior.reentrySentinel.reentryViolations
        let answer = call(self, side)
        guard behavior.reentrySentinel.reentryViolations == before else { return .reentered }
        return .answered(answer)
    }

    /// The host's drain of one join handoff, in the commit's step (plan §7.5 item 4): the
    /// admission through `callOutReporting` (today's `admitThroughTransport` port, provisional
    /// until B3-2), the mailbox, OnJoin as today's lifecycle input applied in this batch, and the
    /// mailbox again. A refusal handoff (denied, stale, a thrown refusal) passes through.
    mutating func joinFlowDrain(
        _ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ handoff: FlowHandoff, itemSequence: Int64,
        executingTickId: Int64, applied: inout KeeperAppliedInputs, joinResults: inout [JoinInputResult]
    ) -> KeeperJoinDrainEnd {
        guard case let .done(value) = handoff.reply, case let .committed(committed, _)? = value as? KeeperJoinFlowAnswer else {
            return .answer(handoff)
        }
        // The refusal's answer is main's for its cause (Review's ruling on #1278 case 3,
        // reconciling #161 and #162 (6)). A re-entry ends the land in the join's own step:
        // `landShuttingDown`, as main's. A failure found in the mailbox: a tickless join answers
        // at the batch's end, so it gets main's `landClosed` (#162 (6)); a tick land's gets
        // `landShuttingDown`.
        /// The refusal for whoever the join answers: a mailed one whose session was admitted names
        /// its entry.
        func refusal(_ cause: any Error, admitted: Bool) -> FlowHandoff {
            guard admitted, case .conversation = handoff.target else { return handoff.replying(.refused(cause)) }
            return handoff.replying(.refused(KeeperJoinFailedAfterAdmission(entry: committed.entryGeneration, refusal: .init(cause))))
        }
        let mailboxRefusal: any Error = behavior.isTickless ? LandInputRejection.landClosed : JoinError.landShuttingDown
        let call = committed.call
        // OnJoin's input is the join's own input turn: it takes the flow item's sequence, which
        // the item took when its result was appended, so the join uses one number, as on main.
        let joinSequence: Int64? = committed.runsOnJoin ? itemSequence : nil
        // Review on #1278 (2): an unnumbered item's identity (negative) never reaches the record,
        // the admission's `joinSequence` or the consumed notice.
        assert(joinSequence.map { $0 >= 0 } ?? true, "#954 case 12: an unnumbered join item's identity reached OnJoin's record")
        var admission: JoinAdmission = .notAdmitted
        if call.admitThroughTransport, side.storedSyncsInTurn, let port = side.attachedTransport {
            let recordsSyncStream = behavior.config.mode == .live && behavior.reevaluationRecorder != nil
            switch callOutReporting(behavior, side, { _, _ in
                port.admitJoiningSessionInStep(playerID: committed.player, clientID: call.clientID, sessionID: call.sessionID, joinSequence: joinSequence, entryGeneration: committed.entryGeneration, recordsSyncStream: recordsSyncStream)
            }) {
            case .reentered:
                // The port's answer is dropped, so `admitted: false` isn't known: the port may
                // have admitted the session before it re-entered. A mailed join's reply then
                // names no entry; the adapter knows from its own record that it admitted one.
                return .refused(refusal(JoinError.landShuttingDown, admitted: false))
            case let .answered(answer):
                if !answer.syncStreamDrafts.isEmpty {
                    // The drafts' factories report too (fact 3); 5b-2b-2 stages the clear marker.
                    let before = behavior.reentrySentinel.reentryViolations
                    recordSyncStream(behavior, side, answer.syncStreamDrafts)
                    if behavior.reentrySentinel.reentryViolations != before {
                        return .refused(refusal(JoinError.landShuttingDown, admitted: answer.admission.isAdmitted))
                    }
                }
                admission = answer.admission
            }
        }
        // The #161 re-read after the admission: a failure posted meanwhile (the admission's own
        // gate close) is taken first (#1335 F5-0). After the engine's entry, so the take is lent.
        takeFailureMail(&side)
        if side.sharedNotedFailure.failure != nil || side.failure != nil { return .refused(refusal(mailboxRefusal, admitted: admission.isAdmitted)) }
        if let joinSequence {
            let lifecycle = PendingLifecycleItem(
                sequence: joinSequence, kind: .join, playerID: committed.player, clientID: call.clientID, sessionID: call.sessionID,
                deviceID: call.deviceID, isGuest: call.isGuest, metadata: call.metadata,
                heldResolverOutputs: committed.outputs, resolvedAtTick: lastCommittedTickId
            )
            applyLifecycleItem(behavior, &side, lifecycle, executingTickId: executingTickId, into: &applied)
            joinResults.append(JoinInputResult(sequence: joinSequence))
            takeFailureMail(&side)
            if side.sharedNotedFailure.failure != nil || side.failure != nil { return .refused(refusal(mailboxRefusal, admitted: admission.isAdmitted)) }
        }
        let answer = KeeperJoinFlowAnswer.committed(committed, admitted: admission.isAdmitted)
        return .answer(handoff.replying(.done(answer)))
    }
}
