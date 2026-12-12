// Tests/SwiftStateTreeTests/KeeperMembershipTests.swift
//
// The membership sub-model (#1382, Notes/design/keeper-submodels.md §7, step 1): its methods
// keep I1–I3, the teardown's clear included, and a seeded run of random calls keeps them after
// every call.

import Foundation
import Testing
import SwiftStateTurns
@testable import SwiftStateTree

@Suite("The membership sub-model keeps its invariants (#1382)")
struct KeeperMembershipTests {
    private let p1 = PlayerID("p1")
    private let p2 = PlayerID("p2")

    @Test("A place is reserved from the attempt's begin to its end")
    func placeFromBeginToEnd() {
        var membership = KeeperMembership()
        membership.beginAttempt(1, requested: p1, sessionID: SessionID("a"), holdsPlace: true)
        #expect(membership.rejoinReservations[p1]?.count == 1)
        #expect(membership.joinAttempts[1]?.place != nil)
        #expect(membership.invariantViolations().isEmpty)
        membership.endAttempt(1)
        #expect(membership.rejoinReservations[p1] == nil, "an ended attempt's place stayed reserved")
        #expect(membership.joinAttempts[1] == nil)
        #expect(membership.invariantViolations().isEmpty)
    }

    @Test("Two attempts of one player each hold their own place: releasing one leaves the other's")
    func overlappingAttempts() throws {
        var membership = KeeperMembership()
        membership.beginAttempt(1, requested: p1, sessionID: SessionID("a"), holdsPlace: true)
        membership.beginAttempt(2, requested: p1, sessionID: SessionID("b"), holdsPlace: true)
        #expect(membership.rejoinReservations[p1]?.count == 2)
        membership.releasePlace(1)
        #expect(membership.joinAttempts[1]?.place == nil)
        let second = try #require(membership.joinAttempts[2]?.place)
        #expect(membership.rejoinReservations[p1] == [second], "releasing one attempt's place ended the other's")
        membership.releasePlace(1)
        #expect(membership.rejoinReservations[p1]?.count == 1, "a second release of the same attempt ended another's place")
        #expect(membership.invariantViolations().isEmpty)
    }

    /// The I1 fix (P3: 18 I1 lines over the full suite, all after a teardown's clear): the
    /// teardown cleared every reservation and left the attempts' places, which then named places
    /// no longer reserved.
    @Test("The teardown's clear leaves no attempt holding a place that isn't reserved (I1)")
    func teardownClearKeepsI1() {
        var membership = KeeperMembership()
        membership.beginAttempt(1, requested: p1, sessionID: SessionID("a"), holdsPlace: true)
        membership.beginAttempt(2, requested: p2, sessionID: SessionID("b"), holdsPlace: false)
        membership.clearForTeardown()
        #expect(membership.invariantViolations() == [], "the teardown's clear broke an invariant")
        #expect(membership.rejoinReservations.isEmpty)
        #expect(membership.joinAttempts.count == 2, "the clear ended an attempt; its flow instance ends it")
        #expect(membership.joinAttempts[1]?.place == nil)
        // The attempt's later end is a no-op on the places.
        membership.endAttempt(1)
        #expect(membership.invariantViolations().isEmpty)
    }

    @Test("A leave's end matches its generation; the drain's start ends them all")
    func leavesInFlight() {
        var counter = EpochCounter()
        let first = counter.next(), second = counter.next()
        var membership = KeeperMembership()
        membership.noteLeaveBegan(p1, generation: first)
        let endedOther = membership.endLeave(p1, generation: second)
        #expect(!endedOther, "a leave of another generation was ended")
        #expect(membership.leavesInFlight[p1] == first)
        let ended = membership.endLeave(p1, generation: first)
        #expect(ended)
        #expect(membership.leavesInFlight[p1] == nil)
        let endedAgain = membership.endLeave(p1, generation: first)
        #expect(!endedAgain, "a second end reported an end")
        membership.noteLeaveBegan(p1, generation: first)
        membership.noteLeaveBegan(p2, generation: second)
        membership.endAllLeaves()
        #expect(membership.leavesInFlight.isEmpty)
    }

    @Test("A keeper leave marks only that session's attempts of that player")
    func sessionLeftMarksItsAttempts() {
        var membership = KeeperMembership()
        membership.beginAttempt(1, requested: p1, sessionID: SessionID("a"), holdsPlace: false)
        membership.beginAttempt(2, requested: p1, sessionID: SessionID("b"), holdsPlace: false)
        membership.beginAttempt(3, requested: p2, sessionID: SessionID("a"), holdsPlace: false)
        membership.noteSessionLeft(of: p1, sessionID: SessionID("a"))
        #expect(membership.joinAttempts[1]?.sessionLeft == true)
        #expect(membership.joinAttempts[2]?.sessionLeft == false)
        #expect(membership.joinAttempts[3]?.sessionLeft == false)
    }

    @Test("Attempt numbers count up from one")
    func attemptNumbers() {
        var membership = KeeperMembership()
        let first = membership.takeAttemptNumber()
        let second = membership.takeAttemptNumber()
        #expect(first == 1)
        #expect(second == 2)
        #expect(membership.joinAttemptNumbers == 2)
    }

    /// Random calls from a fixed seed (printed on failure): after every call I1–I3 hold, and the
    /// reservations are exactly the places the live attempts hold.
    @Test("A seeded run of random calls keeps every invariant after every call", arguments: [UInt64(1), 7, 1382, 0xDEAD_BEEF])
    func seededRandomCalls(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var membership = KeeperMembership()
        var generations = EpochCounter()
        let players = [p1, p2, PlayerID("p3")]
        let sessions = [SessionID("a"), SessionID("b")]
        var leaves: [(PlayerID, Epoch)] = []
        for step in 0..<2_000 {
            let player = players[Int(random.next() % UInt64(players.count))]
            let live = membership.joinAttempts.keys.sorted()
            let call: String
            switch random.next() % 9 {
            case 0, 1:
                let number = membership.takeAttemptNumber()
                let holdsPlace = random.next() % 2 == 0
                membership.beginAttempt(number, requested: player, sessionID: sessions[Int(random.next() % 2)], holdsPlace: holdsPlace)
                call = "begin \(number) \(player.rawValue) place:\(holdsPlace)"
            case 2:
                guard let attempt = live.randomElement(using: &random) else { continue }
                membership.releasePlace(attempt)
                call = "release \(attempt)"
            case 3, 4:
                guard let attempt = live.randomElement(using: &random) else { continue }
                membership.endAttempt(attempt)
                call = "end \(attempt)"
            case 5:
                membership.noteSessionLeft(of: player, sessionID: sessions[Int(random.next() % 2)])
                call = "session left \(player.rawValue)"
            case 6:
                let generation = generations.next()
                membership.noteLeaveBegan(player, generation: generation)
                leaves.append((player, generation))
                call = "leave began \(player.rawValue)"
            case 7:
                if random.next() % 8 == 0 {
                    membership.clearForTeardown()
                    call = "teardown"
                } else if let leave = leaves.randomElement(using: &random) {
                    _ = membership.endLeave(leave.0, generation: leave.1)
                    call = "end leave \(leave.0.rawValue)"
                } else { continue }
            default:
                membership.endAllLeaves()
                call = "end all leaves"
            }
            let violations = membership.invariantViolations()
            #expect(violations.isEmpty, "seed \(seed), step \(step) (\(call)): \(violations)")
            var held: [PlayerID: Set<Epoch>] = [:]
            for attempt in membership.joinAttempts.values {
                if let place = attempt.place { held[attempt.requested, default: []].insert(place) }
            }
            #expect(held == membership.rejoinReservations, "seed \(seed), step \(step) (\(call)): reservations aren't the attempts' places")
            if !violations.isEmpty || held != membership.rejoinReservations { return }
        }
    }
}

/// A seeded generator (SplitMix64): the run repeats from its seed.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
