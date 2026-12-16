// The keeper's join and leave state as a sub-model (#1382, Notes/design/keeper-submodels.md §7,
// step 1). Its fields change only through the methods below: this file holds nothing else, and
// nothing here is `fileprivate`, so the compiler rejects a write from anywhere else.

import SwiftStateTurns

/// The keeper's join and leave state (#954 F3, plan `2026-12-11-flip-join-to-flow.md` §6): plain
/// data, no framework. Land state it needs comes in as parameters. The player entries
/// (`KeeperModel.players`) and their generation counter stay on the model for now (step 2 moves
/// them here, after F4 and F5).
///
/// Invariants (`invariantViolations()`):
/// - I1: an attempt that holds a place has it in its player's reservations.
/// - I2: no player maps to an empty reservation set.
/// - I3: every reservation epoch, and every attempt's place, was issued by the epoch counter.
/// - I4: every reserved place is held by a live attempt of that player (the reverse of I1).
/// - I5: every leave flow's window was keyed by a number the counter issued.
@PlainData @SubModel
struct KeeperMembership {
    /// Places reserved for duplicate logins that are between their cap check and their insert
    /// (#852): one reservation per pending attempt, not one per player. The kick of the old
    /// session awaits and the player's entry is gone meanwhile; a reservation keeps its place, so a
    /// newcomer can't take it. Overlapping logins of one player each hold their own, so the end of
    /// one never frees the place another still waits for. Only `joinReportingAdmission` reserves;
    /// teardown clears them all.
    private(set) var rejoinReservations: [PlayerID: Set<Epoch>] = [:]
    private(set) var rejoinReservationEpochs: EpochCounter = EpochCounter()
    /// The players whose leave is between its entry's removal and its OnLeave input's apply or
    /// drop (#943; #1097 step 6, §4.7.1), by the leaving entry's generation: L1 sets it for
    /// every leave that queues an input, and the segment that applies or drops that input ends
    /// it. A join of the player meanwhile waits for it (the join flow's takeover gate), so the join's
    /// resolvers start only after that OnLeave's write.
    private(set) var leavesInFlight: [PlayerID: Epoch] = [:]
    /// The join flow's attempts in flight (#954 5b-2b), by the attempt number its begin took
    /// (`joinAttemptNumbers`): each one's requested player.
    private(set) var joinAttempts: [UInt64: KeeperJoinAttempt] = [:]
    private(set) var joinAttemptNumbers: UInt64 = 0
    /// Whether a join flow's input turn takes a record number: the land has OnJoin and is live
    /// (#954 5b-2b, case 12). Set once at the keeper's init.
    private(set) var joinInputTurnTakesSequence: Bool = true
    /// The leave flows' windows (#1335 F4a), by the number their begin took
    /// (`leaveFlowNumbers`): the leave in flight each opened, until its append resolved it or the
    /// release of `leaveWindow` ended it.
    private(set) var leaveFlowWindows: [UInt64: KeeperLeaveFlowWindow] = [:]
    private(set) var leaveFlowNumbers: UInt64 = 0

    // MARK: Attempts

    /// The next join attempt's number.
    mutating func takeAttemptNumber() -> UInt64 {
        joinAttemptNumbers += 1
        return joinAttemptNumbers
    }

    /// Set once at the keeper's init: whether a join flow's input turn takes a record number.
    mutating func setJoinInputTurnTakesSequence(_ takes: Bool) {
        joinInputTurnTakesSequence = takes
    }

    /// Records attempt `attempt`'s intake: its requested player and, when it returns to an entry
    /// it took over or a leave in flight, the player's place.
    mutating func beginAttempt(_ attempt: UInt64, requested: PlayerID, sessionID: SessionID, holdsPlace: Bool, routerAttempt: UInt64? = nil) {
        var place: Epoch?
        if holdsPlace {
            let epoch = rejoinReservationEpochs.next()
            rejoinReservations[requested, default: []].insert(epoch)
            place = epoch
        }
        joinAttempts[attempt] = KeeperJoinAttempt(requested: requested, sessionID: sessionID, place: place, routerAttempt: routerAttempt)
    }

    /// F-a: a keeper leave of `sessionID`'s player marks that session's join attempts in flight,
    /// which their resolve and commit links refuse as superseded (main's answer for a leave
    /// during OnJoin's resolvers, R2).
    mutating func noteSessionLeft(of player: PlayerID, sessionID: SessionID) {
        for (key, record) in joinAttempts where record.sessionID == sessionID && record.requested == player {
            joinAttempts[key]?.sessionLeft = true
        }
    }

    /// Ends attempt `attempt`'s place, at its insert or its end; idempotent.
    mutating func releasePlace(_ attempt: UInt64) {
        guard let record = joinAttempts[attempt], let place = record.place else { return }
        endReservation(place, of: record.requested)
        joinAttempts[attempt]?.place = nil
    }

    /// Ends attempt `attempt`'s record and its place. Every exit of the instance runs it once,
    /// through the acquire's release.
    mutating func endAttempt(_ attempt: UInt64) {
        releasePlace(attempt)
        joinAttempts[attempt] = nil
    }

    /// Ends one attempt's reservation; idempotent, and it leaves the player's other attempts' ones.
    private mutating func endReservation(_ reservation: Epoch, of playerID: PlayerID) {
        guard var epochs = rejoinReservations[playerID] else { return }
        epochs.remove(reservation)
        rejoinReservations[playerID] = epochs.isEmpty ? nil : epochs
    }

    // MARK: Leaves in flight

    /// A leave of `playerID`'s entry with `generation` began: its entry is removed and its OnLeave
    /// input is queued.
    mutating func noteLeaveBegan(_ playerID: PlayerID, generation: Epoch) {
        leavesInFlight[playerID] = generation
    }

    /// Ends the leave of the entry with `generation`. Whether it ended one: a marker of another
    /// generation is left alone.
    mutating func endLeave(_ playerID: PlayerID, generation: Epoch) -> Bool {
        guard leavesInFlight[playerID] == generation else { return false }
        leavesInFlight[playerID] = nil
        return true
    }

    /// Ends every leave in flight (the drain's start). Idempotent.
    mutating func endAllLeaves() {
        leavesInFlight.removeAll()
    }

    // MARK: Leave flows

    /// The next leave flow's number.
    mutating func takeLeaveFlowNumber() -> UInt64 {
        leaveFlowNumbers += 1
        return leaveFlowNumbers
    }

    /// A leave flow's intake: the window its begin opened for `playerID`'s entry with `generation`.
    mutating func beginLeaveFlow(_ number: UInt64, of playerID: PlayerID, generation: Epoch) {
        leaveFlowWindows[number] = KeeperLeaveFlowWindow(player: playerID, generation: generation)
    }

    /// A leave flow's append ran: the pending item, or the append's own drop, owns the window.
    mutating func resolveLeaveFlow(_ number: UInt64) {
        leaveFlowWindows[number]?.resolved = true
    }

    /// The release of a leave flow's window, on every exit of its instance: the window it opened,
    /// when no append resolved it (the caller ends it and counts the drop); nil otherwise.
    mutating func endLeaveFlow(_ number: UInt64) -> KeeperLeaveFlowWindow? {
        guard let window = leaveFlowWindows.removeValue(forKey: number), !window.resolved else { return nil }
        return window
    }

    // MARK: Teardown

    /// The teardown's clear: every reservation, and every attempt's place with it, so no attempt
    /// holds a place that isn't reserved (I1). The attempts themselves stay until their flow
    /// instances end (`endAttempt`); the players and their services stay with the caller.
    mutating func clearForTeardown() {
        rejoinReservations.removeAll()
        for key in joinAttempts.keys where joinAttempts[key]?.place != nil {
            joinAttempts[key]?.place = nil
        }
    }

    // MARK: Invariants

    func invariantViolations() -> [String] {
        var violations: [String] = []
        let lastIssued = rejoinReservationEpochs.lastIssued
        for (number, attempt) in joinAttempts.sorted(by: { $0.key < $1.key }) {
            guard let place = attempt.place else { continue }
            if !(rejoinReservations[attempt.requested]?.contains(place) ?? false) {
                violations.append("I1: attempt \(number)'s place \(place) isn't reserved for \(attempt.requested.rawValue)")
            }
            if place > lastIssued {
                violations.append("I3: attempt \(number)'s place \(place) is past the last issued \(lastIssued)")
            }
        }
        for number in leaveFlowWindows.keys.sorted() where number > leaveFlowNumbers {
            violations.append("I5: leave flow \(number)'s window is past the last number \(leaveFlowNumbers)")
        }
        for (player, places) in rejoinReservations.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if places.isEmpty {
                violations.append("I2: \(player.rawValue) has an empty reservation set")
            }
            for place in places.sorted() where !joinAttempts.values.contains(where: { $0.requested == player && $0.place == place }) {
                violations.append("I4: \(player.rawValue)'s reservation \(place) is held by no attempt")
            }
            for place in places.sorted() where place > lastIssued {
                violations.append("I3: \(player.rawValue)'s reservation \(place) is past the last issued \(lastIssued)")
            }
        }
        return violations
    }
}
