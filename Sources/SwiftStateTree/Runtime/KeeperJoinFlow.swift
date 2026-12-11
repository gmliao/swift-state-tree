// The keeper's join as a flow (#954 step 5b-2b, chain-api plan §3.1 and §7.5): behind the
// `KeeperJoinPath` switch, default `.flow` since 5c; `KEEPER_JOIN_PATH=drive` selects the old
// `joinDrive` until F2 deletes it. This file holds the switch,
// D55's per-player table and the join attempts' records the flow's links read.

import Foundation
import SwiftStateTurns

/// The keeper's environment keys that aren't part of the public `EnvKeys` list: debug and test
/// switches only.
enum KeeperEnvKeys {
    /// `flow` (default) or `drive`: which path a live keeper's join takes (#954 5b). A debug and
    /// test switch until the old path is deleted (5c, F2); never set it in production.
    static let joinPath = "KEEPER_JOIN_PATH"
}

/// Which path a live keeper's join takes (#954 5b): today's hand-driven segments, or the join
/// flow. Fixed at the keeper's init.
package enum KeeperJoinPath: String, Sendable {
    case drive
    case flow

    /// The path a keeper built in this task takes, over the environment's (tests: one keeper per
    /// path in one process, as `TickLoopClock.forNewKeepers` picks a clock). Nil: the environment.
    @TaskLocal package static var forNewKeepers: KeeperJoinPath?

    /// The path a new live keeper takes: the task's choice, else the environment's.
    package static var current: KeeperJoinPath { forNewKeepers ?? fromEnvironment() }

    /// The process's choice: `KEEPER_JOIN_PATH`, `.flow` when unset or unknown (#954 5c, F1).
    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> KeeperJoinPath {
        let raw = EnvHelpers.getEnvString(key: KeeperEnvKeys.joinPath, defaultValue: KeeperJoinPath.flow.rawValue, environment: environment)
        return KeeperJoinPath(rawValue: raw.lowercased()) ?? .flow
    }
}

/// D55's key (#954, #1190): a player, in the join's own `GenerationTable`. Its own type, so no
/// other table's reservation or ticket is accepted (`Generations.swift`'s header rule).
@TurnKey
struct KeeperJoinPlayerKey: Hashable, Sendable {
    let player: PlayerID
}

/// One join attempt of the flow, from its intake to its end (#954 5b-2b): the player it named,
/// and its place in D55's order. Removed by the instance's end (`flowReleaseAcquired`).
@PlainData
struct KeeperJoinAttempt: Sendable {
    /// The player the session asked for, and the one it joins as (#1309): the pending name a
    /// newer attempt's check 3 reads (main's `record.names(P)`).
    let requested: PlayerID
    /// D55's reservation, taken at intake and issued for the player by the resolve link's
    /// `apply`; withdrawn on every other exit.
    let reservation: Reservation<KeeperJoinPlayerKey>
    /// The router's attempt (G1): this record's place in the request order; nil for a direct join.
    let routerAttempt: UInt64?
    /// The joining session, which a keeper leave of that session matches (F-a).
    let sessionID: SessionID
    /// F-a (Review on #1278): a keeper leave of this session came while the attempt was in
    /// flight. Main inserts before OnJoin's resolvers, so such a leave removes the entry and the
    /// join is superseded; here there is no entry yet, so the resolve and commit links read this.
    var sessionLeft: Bool = false
    /// The returning player's place (`rejoinReservations`), held from intake to the insert or the
    /// attempt's end when its entry was taken over or its leave is in flight (#852).
    var place: Epoch?
}

extension KeeperModel {
    /// F-a: a keeper leave of `sessionID`'s player marks that session's join attempts in flight,
    /// which their resolve and commit links refuse as superseded (main's answer for a leave
    /// during OnJoin's resolvers, R2).
    mutating func joinAttemptsNoteLeave(of player: PlayerID, sessionID: SessionID) {
        for (key, record) in joinAttempts where record.sessionID == sessionID && record.requested == player {
            joinAttempts[key]?.sessionLeft = true
        }
    }

    /// Records attempt `attempt`'s intake: its requested player, a D55 reservation, and, when it
    /// returns to an entry it took over or a leave in flight, the player's place.
    mutating func joinAttemptBegin(_ attempt: UInt64, requested: PlayerID, sessionID: SessionID, routerAttempt: UInt64?, holdsPlace: Bool) -> Reservation<KeeperJoinPlayerKey> {
        let reservation = joinIssues.reserve()
        var place: Epoch?
        if holdsPlace {
            let epoch = rejoinReservationEpochs.next()
            rejoinReservations[requested, default: []].insert(epoch)
            place = epoch
        }
        joinAttempts[attempt] = KeeperJoinAttempt(requested: requested, reservation: reservation, routerAttempt: routerAttempt, sessionID: sessionID, place: place)
        return reservation
    }

    /// Ends attempt `attempt`'s place, at its insert or its end; idempotent.
    mutating func joinAttemptReleasePlace(_ attempt: UInt64) {
        guard let record = joinAttempts[attempt], let place = record.place else { return }
        endRejoinReservation(place, of: record.requested)
        joinAttempts[attempt]?.place = nil
    }

    /// Ends attempt `attempt`'s record: its reservation is withdrawn (a no-op once issued) and its
    /// pending name goes. Every exit of the instance runs it once, through the acquire's release.
    mutating func joinAttemptEnd(_ attempt: UInt64) {
        joinAttemptReleasePlace(attempt)
        guard let record = joinAttempts.removeValue(forKey: attempt) else { return }
        joinIssues.withdraw(record.reservation)
        // G1's marks, as D55's: a mark stays while a live attempt older than it may still check it.
        joinAttemptMarks = joinAttemptMarks.filter { mark in
            joinAttempts.values.contains { ($0.routerAttempt ?? 0) < mark.value }
        }
    }

    /// G1 (plan rev 0.5.19): main's `staleJoinAttempt` for an attempt with a router number, on
    /// keeper state: a member of `player` from another session that joined with a newer
    /// attempt, a newer live attempt that names `player`, or a newer attempt for `player` that
    /// passed CanJoin and has ended while an older one is live (the mark).
    func joinAttemptIsStale(_ player: PlayerID, attempt routerAttempt: UInt64, of call: KeeperJoinFlowCall) -> Bool {
        if let entry = players[player], entry.lastSessionID != call.sessionID, (entry.routerAttempt ?? 0) > routerAttempt { return true }
        if let mark = joinAttemptMarks[player], mark > routerAttempt {
            joinStaleTripwire("G1's mark")
            return true
        }
        let newer = joinAttempts.contains { key, other in
            key != call.attempt && (other.routerAttempt ?? 0) > routerAttempt && other.requested == player
        }
        if newer { joinStaleTripwire("G1's newer live attempt (check 3 in the router's order)") }
        return newer
    }

    /// Flip plan §5 (#954 5c, Review on #1311): a stale check that #1309 left without an input.
    /// Since a join joins as the player it requested, a newer intake for the same player
    /// supersedes the older instance (the intake's `player:<requested>` scope) before its resolve
    /// link's `validate` reads these checks. A debug build traps here, so the flip's full `.flow`
    /// sweep shows any input that still reaches one; the delete PR (F2) removes those that stay at
    /// zero. Release builds keep the refusal.
    func joinStaleTripwire(_ check: String) {
        #if DEBUG
        preconditionFailure("#954 flip §5 tripwire: the join flow's \(check) refused an attempt; the plan says nothing reaches it after #1309")
        #endif
    }

    /// Check 3's requested half (plan §7.5 item 1): a newer attempt, still in flight, asked for
    /// `player`. Newer is a later reservation: keeper begins run in started order while the
    /// membership queue holds the order (#234, until B3-2).
    func joinNewerAttemptNames(_ player: PlayerID, than reservation: Reservation<KeeperJoinPlayerKey>) -> Bool {
        joinAttempts.values.contains { $0.requested == player && $0.reservation.epoch > reservation.epoch }
    }
}

// MARK: - The flow's values

/// The join flow's call (#954 5b-2b): the plain part of `KeeperJoinCall`. The call's references
/// (its services, the insert's mark) are in `KeeperFlowReads`' row for `caller`, and its cancel
/// is the caller's flag there.
@PlainData
struct KeeperJoinFlowCall: FlowValue {
    /// The attempt's number, taken by the `.join` step that begins the flow: the key of its
    /// record (`joinAttempts`) and of its release.
    let attempt: UInt64
    /// The router's attempt (G1), as the call carried it; nil for a direct join.
    let routerAttempt: UInt64?
    /// The join's caller: every flow join is a call (the `.join` step's input).
    let caller: InputID
    let requested: PlayerID
    let deviceID: String?
    let isGuest: Bool
    let metadata: [String: String]
    let isVerified: Bool
    let clientID: ClientID
    let sessionID: SessionID
    let admitThroughTransport: Bool

    init(attempt: UInt64, caller: InputID, _ call: KeeperJoinCall) {
        self.attempt = attempt
        self.routerAttempt = call.routerAttempt
        self.caller = caller
        self.requested = PlayerID(call.session.playerID)
        self.deviceID = call.session.deviceID
        self.isGuest = call.session.isGuest
        self.metadata = call.session.metadata
        self.isVerified = call.session.isVerified
        self.clientID = call.clientID
        self.sessionID = call.sessionID
        self.admitThroughTransport = call.admitThroughTransport
    }

    /// The session CanJoin is given, as the call carried it.
    var session: PlayerSession {
        PlayerSession(playerID: requested.rawValue, deviceID: deviceID, isGuest: isGuest, metadata: metadata, isVerified: isVerified)
    }
}

/// What intake admitted: the call, its D55 reservation, and the one leave of the requested
/// player the takeover gate waits for (one in flight, or the one intake started).
@PlainData
struct KeeperJoinAdmitted: FlowValue {
    let call: KeeperJoinFlowCall
    let reservation: Reservation<KeeperJoinPlayerKey>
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

/// The resolve link's result: CanJoin allowed the requested player, issued in D55's table.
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

extension KeeperModel {
    /// F-c (Review on #1278): a join refused because its resolvers failed arms the empty-room
    /// check, as main's rollback of a failed OnJoin does (`onJoinResolversFailed`). The merged
    /// prepare can't tell CanJoin's resolvers from OnJoin's, so any resolver failure arms it;
    /// main arms none for a CanJoin denial or a land nobody joined (filed separately).
    /// `scheduleDestroyIfNeeded` itself checks that the land is empty and not draining. The
    /// worker's failure ends the instance at its result seam (`onFailure`), outside a batch, so
    /// this reads the result the step took, after the step ended the instance.
    func joinResultArmsEmptyRoom(_ seam: FlowSeam, _ result: Result<any FlowValue, any Error>) -> Bool {
        guard case let .failure(error) = result, error is ResolverExecutionError else { return false }
        return !flowIsLive(seam.instance)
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
        links = Dictionary(uniqueKeysWithValues: ["intake", "takeover", "resolve", "commit"].map { ($0, index($0)) })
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
        // Everywhere else main tells the join the land shuts down: a takeover wait (J2c's
        // kick, W5 #943), resolvers in flight (J4, `drainStartClearsWhileOnJoinIsHeld`),
        // intake, and a begin on a land that already ended (`ensureInitialized`).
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

/// The call's non-plain parts, under its caller in `KeeperFlowReads` (Review on 5b-2b-1, c1–c3).
struct KeeperJoinCallRow: Sendable {
    let attempt: UInt64
    let services: LandServices
    let inserted: (@Sendable () -> Void)?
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
    func registerJoin(_ caller: InputID, _ row: KeeperJoinCallRow, cancelled: @escaping @Sendable () -> Bool) {
        setCallerFlag(caller, cancelled)
        withJoinRows { $0[caller] = row }
    }

    /// The row of `caller`, for a link body through the frame (`KeeperFlowFrame.joinRow`).
    func joinRow(_ caller: InputID) -> KeeperJoinCallRow? {
        withJoinRows { $0[caller] }
    }

    func parkResolverInputs(_ caller: InputID, _ inputs: KeeperJoinResolverInputs) {
        withJoinRows { $0[caller]?.resolverInputs = inputs }
    }

    /// The worker's take: once, removing them. A row its join's end kept for this take
    /// (`endedBeforeTake`) goes with it.
    func takeResolverInputs(_ caller: InputID) -> KeeperJoinResolverInputsTake {
        withJoinRows { rows in
            // A draining land drops every row at its prune, kept ones too: nothing waits there.
            // The flag is read here, under the rows' lock, after the row was found missing: read
            // before the lock, a drain could set it and prune the row in between, and the take
            // would report `.missing` (a trap) for a row the drain removed. A prune removes a row
            // with parked inputs only after it read the flag set (`pruneJoinRows`), and the flag
            // never clears, so once that removal is visible under this lock the flag reads set
            // here too (check-then-act under one lock).
            guard let row = rows[caller] else { return drainFlag.isSet ? .ended : .missing }
            if row.endedBeforeTake {
                rows[caller] = nil
                return .ended
            }
            rows[caller]?.resolverInputs = nil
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
        let ended: [InputID] = withJoinRows { rows in
            if ending {
                for (caller, row) in rows where row.endedBeforeTake { rows[caller] = nil }
            }
            let ended = rows.filter { !$0.value.endedBeforeTake && !live($0.value.attempt) }.map(\.key)
            for caller in ended {
                if !ending, rows[caller]?.resolverInputs != nil {
                    rows[caller]?.endedBeforeTake = true
                } else {
                    rows[caller] = nil
                }
            }
            return ended
        }
        for caller in ended { setCallerFlag(caller, nil) }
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
    func joinRow(_ caller: InputID, _ behavior: KeeperBehavior) -> KeeperJoinCallRow? {
        behavior.flowReads?.joinRow(caller)
    }
}

// MARK: - The definition

extension KeeperModel {
    /// The join flow (plan §3.1, §7.5 rev 0.5.18): intake, the takeover gate, resolve (the merged
    /// resolvers, CanJoin and D55's issue, in the join's input turn), then the commit (the
    /// capacity checks and the insert). The commit's answer goes to the host, whose drain admits
    /// the session and runs OnJoin in the same step (`repliesThroughHost`).
    static func joinFlowDefinition(_ behavior: KeeperBehavior) -> FlowDefinition<KeeperModel> {
        flow("join", call: KeeperJoinFlowCall.self)
            .validate("intake", yields: KeeperJoinAdmitted.self,
                      supersedes: { call in FlowScope("player:\(call.requested.rawValue)") },
                      acquires: "reservation") { m, _, call -> FlowVerdict<KeeperJoinIntakePlan> in
                m.joinIntake(behavior, call)
            } apply: { m, frame, call, plan in
                m.joinIntakeApply(behavior, &frame, call, plan)
            }
            .gate("takeover", yields: KeeperJoinAdmitted.self, maxRuns: 2) { m, _, admitted, _ in
                // The one leave intake named: its end, applied or dropped (the window marker ends
                // on both, `endLeaveInFlight`).
                if let leave = admitted.leave, m.leavesInFlight[admitted.call.requested] == leave {
                    return .wait(.leaveEnd(admitted.call.requested, generation: leave))
                }
                return .open(admitted)
            }
            .prepare("resolve", resolving: KeeperJoinResolved.self, yields: KeeperJoinDecidedValue.self, runsIn: .inputTurn) { m, frame, gated in
                m.joinParkResolverInputs(behavior, frame, gated.value)
                return KeeperJoinResolveAsk(admitted: gated.value)
            } run: { ask, worker in
                try await KeeperModel.joinRunResolvers(ask, worker.behavior)
            } validate: { m, frame, resolved -> FlowVerdict<PlayerID> in
                m.joinResolveVerdict(behavior, frame, resolved)
            } apply: { m, _, resolved, player in
                let call = resolved.admitted.call
                if let routerAttempt = call.routerAttempt {
                    // G1: the router's order; D55's reservation is withdrawn at the attempt's end.
                    m.joinAttemptMarks[player] = max(m.joinAttemptMarks[player] ?? 0, routerAttempt)
                } else {
                    // D55's issue: the high mark this writes outlives the attempt (case 7c).
                    let issued = m.joinIssues.issue(KeeperJoinPlayerKey(player: player), reserved: resolved.admitted.reservation)
                    assert(issued != .superseded, "validate checked canIssue in this segment")
                }
                return KeeperJoinDecidedValue(admitted: resolved.admitted, player: player, outputs: resolved.outputs)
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

    /// Intake's check (link 0, the begin's step): the requested player's identity rule, then
    /// what the takeover gate waits for.
    func joinIntake(_ behavior: KeeperBehavior, _ call: KeeperJoinFlowCall) -> FlowVerdict<KeeperJoinIntakePlan> {
        if refusesUnverifiedFlowJoin(behavior, call, of: call.requested) { return .refuse(JoinError.alreadyJoined) }
        if let leaving = leavesInFlight[call.requested] { return .accept(.awaitLeave(leaving)) }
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
    /// and a live entry's leave (L1, on the frame's side; the `.join` step drives the rest).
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
            leave = leavesInFlight[player]
            holdsPlace = true
        }
        let reservation = joinAttemptBegin(call.attempt, requested: player, sessionID: call.sessionID, routerAttempt: call.routerAttempt, holdsPlace: holdsPlace)
        return KeeperJoinAdmitted(call: call, reservation: reservation, leave: leave)
    }

    /// The flow's identity rule (#1097 step 6, §4.7.3): an unverified session, on a land that
    /// didn't opt in, doesn't take a player that has an entry or another attempt in flight.
    func refusesUnverifiedFlowJoin(_ behavior: KeeperBehavior, _ call: KeeperJoinFlowCall, of player: PlayerID) -> Bool {
        guard !call.isVerified, !behavior.ops.config.unverifiedTakeover else { return false }
        return players[player] != nil
            || joinAttempts.contains { $0.key != call.attempt && $0.value.requested == player }
    }

    /// The resolve link's `prepare`: the merged resolvers' contexts, built read-only from the
    /// frame's side as main builds them, parked for the worker (Review's Q1). One context, under
    /// the requested player and the call's services, reading no entry of that player (#1309,
    /// main's `canJoinContext`: a returning player's old entry lends nothing to the join).
    func joinParkResolverInputs(_ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ admitted: KeeperJoinAdmitted) {
        let call = admitted.call
        guard let reads = behavior.flowReads, let row = reads.joinRow(call.caller) else { return }
        let side = frame.side
        let ctx = makeContext(behavior, side, playerID: call.requested, clientID: call.clientID, sessionID: call.sessionID,
                              servicesOverride: row.services, deviceID: call.deviceID, isGuest: call.isGuest, metadata: call.metadata,
                              readsEntry: false)
        let resolverContext = ResolverContext(landContext: ctx, actionPayload: nil, eventPayload: nil, currentState: state)
        reads.parkResolverInputs(call.caller, KeeperJoinResolverInputs(resolverContext: resolverContext, landContext: ctx, counter: side.sharedAbandonmentCounter))
    }

    /// CanJoin's and OnJoin's resolvers, merged by name (one run per type), in the worker.
    static func joinRunResolvers(_ ask: KeeperJoinResolveAsk, _ behavior: KeeperBehavior) async throws -> KeeperJoinResolved {
        var seen: Set<String> = []
        let executors = (behavior.ops.canJoinResolverExecutors + behavior.ops.onJoinResolverExecutors).filter { seen.insert($0.resolverName).inserted }
        // The take comes first, with or without resolvers: it ends the row's parked inputs, and
        // a row a join's end kept for it (`pruneJoinRows`) goes only with it.
        let inputs: KeeperJoinResolverInputs
        switch behavior.flowReads?.takeResolverInputs(ask.admitted.call.caller) ?? .missing {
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

    /// The resolve link's `validate` (plan §7.5 item 1, link 1): CanJoin, then the stale checks
    /// 3 and 4 and D55's issuability for the requested player, the one the join joins as (#1309). Check 1 (the session ended, the
    /// caller cancelled) is the caller's flag, which the engine reads at each seam before the
    /// commit, this link's and the commit's included.
    func joinResolveVerdict(_ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ resolved: KeeperJoinResolved) -> FlowVerdict<PlayerID> {
        let call = resolved.admitted.call
        // F-a: the session left while the resolvers ran (main: the leave removed the entry).
        if joinAttempts[call.attempt]?.sessionLeft == true { return .refuse(JoinError.superseded) }
        var decision: JoinDecision = .allow
        if let canJoin = behavior.ops.canJoin, let row = frame.joinRow(call.caller, behavior) {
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
        // Checks 2 and 3 in the router's order when the join has one (G1, plan rev 0.5.19).
        if let routerAttempt = call.routerAttempt {
            return joinAttemptIsStale(player, attempt: routerAttempt, of: call) ? .refuse(KeeperJoinFlowRefusal.stale(player: player)) : .accept(player)
        }
        // Check 3: a newer attempt in flight asked for this player.
        if joinNewerAttemptNames(player, than: resolved.admitted.reservation) {
            joinStaleTripwire("check 3")
            return .refuse(KeeperJoinFlowRefusal.stale(player: player))
        }
        // Check 2: D55. A newer reservation was issued for this player, also one that has ended.
        if !joinIssues.canIssue(KeeperJoinPlayerKey(player: player), reserved: resolved.admitted.reservation) {
            joinStaleTripwire("D55's issue refusal")
            return .refuse(KeeperJoinFlowRefusal.stale(player: player))
        }
        return .accept(player)
    }

    /// The commit's `validate` (link 2): the drain, the identity rule and the slot on the
    /// player, then the player limit. No wait and no port call: the insert follows in this segment.
    func joinCommitVerdict(_ behavior: KeeperBehavior, _ frame: borrowing KeeperFlowFrame, _ decided: KeeperJoinDecidedValue) -> FlowVerdict<Void> {
        let player = decided.player
        let call = decided.admitted.call
        if frame.side.isDraining { return .refuse(JoinError.landShuttingDown) }
        // F-a: the session left during the takeover wait.
        if joinAttempts[call.attempt]?.sessionLeft == true { return .refuse(JoinError.superseded) }
        if refusesUnverifiedFlowJoin(behavior, call, of: player) { return .refuse(JoinError.alreadyJoined) }
        // The accepted player's slot (plan §3.1): an entry or a leave in flight refuses; the flow
        // starts no takeover inside the turn.
        if players[player] != nil || leavesInFlight[player] != nil { return .refuse(JoinError.alreadyJoined) }
        if let maxPlayers = behavior.ops.config.maxPlayers {
            let returning = joinAttempts[call.attempt]?.place != nil
            if !returning {
                let reservedPlaces = rejoinReservations.reduce(0) { $0 + ($1.value.isEmpty || players[$1.key] != nil ? 0 : 1) }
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

    /// The commit's `apply`: the insert, as `joinInsert` writes it, with the entry's services and
    /// the caller's commit mark. No OnJoin here: the host's drain runs it after the admission.
    mutating func joinInsertFlow(_ behavior: KeeperBehavior, _ frame: inout KeeperFlowFrame, _ decided: KeeperJoinDecidedValue) -> KeeperJoinCommitted {
        let call = decided.admitted.call
        let player = decided.player
        let row = frame.joinRow(call.caller, behavior)
        var entry = KeeperPlayerEntry(deviceID: call.deviceID, isGuest: call.isGuest, metadata: call.metadata)
        entry.clientID = call.clientID
        entry.lastSessionID = call.sessionID
        entry.routerAttempt = call.routerAttempt
        let generation = entryGenerations.next()
        entry.generation = generation
        players[player] = entry
        // Row c's notice, in the step of the insert (#546), as the drive path's `joinInsert`
        // posts it: a registration whose read found no entry sees this insert.
        behavior.entryNotices.post(.inserted(player, generation))
        frame.side.playerServices[player] = (generation: generation, services: row?.services ?? LandServices())
        row?.inserted?()
        joinAttemptReleasePlace(call.attempt)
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
        let reentered = FlowHandoff(caller: handoff.caller, reply: .refused(JoinError.landShuttingDown))
        let mailboxRefusal: any Error = behavior.isTickless ? LandInputRejection.landClosed : JoinError.landShuttingDown
        let refused = FlowHandoff(caller: handoff.caller, reply: .refused(mailboxRefusal))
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
                return .refused(reentered)
            case let .answered(answer):
                if !answer.syncStreamDrafts.isEmpty {
                    // The drafts' factories report too (fact 3); 5b-2b-2 stages the clear marker.
                    let before = behavior.reentrySentinel.reentryViolations
                    recordSyncStream(behavior, side, answer.syncStreamDrafts)
                    if behavior.reentrySentinel.reentryViolations != before { return .refused(reentered) }
                }
                admission = answer.admission
            }
        }
        if side.sharedTransportFailure.failure != nil || side.failure != nil { return .refused(refused) }
        if let joinSequence {
            let lifecycle = PendingLifecycleItem(
                sequence: joinSequence, kind: .join, playerID: committed.player, clientID: call.clientID, sessionID: call.sessionID,
                deviceID: call.deviceID, isGuest: call.isGuest, metadata: call.metadata,
                heldResolverOutputs: committed.outputs, resolvedAtTick: lastCommittedTickId
            )
            applyLifecycleItem(behavior, &side, lifecycle, executingTickId: executingTickId, into: &applied)
            joinResults.append(JoinInputResult(sequence: joinSequence))
            if side.sharedTransportFailure.failure != nil || side.failure != nil { return .refused(refused) }
        }
        let answer = KeeperJoinFlowAnswer.committed(committed, admitted: admission.isAdmitted)
        return .answer(FlowHandoff(caller: handoff.caller, reply: .done(answer)))
    }
}
