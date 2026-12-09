// GenerationTable's reservation bookkeeping: what the table keeps for its reservations, and the
// wrong implementations of it that the answer-level cases (GenerationReservationTests.swift)
// accept. From #1194's review (Codex's probes, adapted to `endAll` ending the reservations).

import SwiftStateTurns
import Testing

@Suite("GenerationTable reservation bookkeeping")
struct GenerationReservationBookkeepingTests {
    @Test("The oldest reservation's own issue, with newer ones outstanding, leaves no mark: nothing outstanding is older than it")
    func olderSuccessDoesNotLeaveAnUnneededMark() {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        let issued = table.issue("p", reserved: older)
        #expect(issued != .superseded)
        #expect(table.reservationCounts == (outstanding: 1, marks: 0))
        table.withdraw(newer)
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("A reservation taken before endAll keeps no mark alive after it, and is answered superseded")
    func fencedReservationDoesNotPinMarksForLaterIssues() {
        var table = GenerationTable<String>()
        let fenced = table.reserve()
        table.endAll()
        for key in ["a", "b", "c", "d"] {
            table.end(table.issue(key))
        }
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))

        let fresh = table.reserve()
        table.end(table.issue("e"))
        table.withdraw(fresh)
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))

        let result = table.issue("a", reserved: fenced)
        #expect(result == .superseded)
        table.withdraw(fenced)
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("endAll drops the marks and ends the reservations; a fenced reservation's issue is superseded")
    func fenceDropsMarksAndReservations() {
        var table = GenerationTable<String>()
        let before = table.reserve()
        table.issue("p")
        #expect(table.reservationCounts == (outstanding: 1, marks: 1))
        table.endAll()
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
        let rejected = table.issue("p", reserved: before)
        #expect(rejected == .superseded)
        #expect(table.ticket(for: "p") == nil)
    }

    @Test("A winning reserved issue's ticket carries the reservation's epoch; the older winner's ticket is replaced")
    func successfulReservedTicketsUseTheirReservedEpochs() throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        let olderResult = table.issue("p", reserved: older)
        let first = try #require(table.ticket(for: "p"))
        let newerResult = table.issue("p", reserved: newer)
        let second = try #require(table.ticket(for: "p"))
        #expect(olderResult == .current(first))
        #expect(newerResult == .current(second))
        #expect(first.epoch == older.epoch)
        #expect(second.epoch == newer.epoch)
        #expect(table.resolve(first) == nil)
        #expect(table.ifCurrent(first) { _ in true } == nil)
    }

    @Test("A refused older attempt doesn't lower the key's mark: an attempt between it and the winner is still refused")
    func aRefusedOlderAttemptDoesNotReplaceTheWinningMark() {
        var table = GenerationTable<String>()
        let oldest = table.reserve()
        let middle = table.reserve()
        let newest = table.reserve()
        let winner = table.issue("p", reserved: newest)
        #expect(winner != .superseded)
        table.end("p")
        let rejected = table.issue("p", reserved: oldest)
        #expect(rejected == .superseded)
        let stillRejected = table.issue("p", reserved: middle)
        #expect(stillRejected == .superseded)
    }

    @Test("A failed renewal marks nothing: a pending attempt still takes the key")
    func failedRenewalDoesNotSupersedePendingAttempt() {
        var table = GenerationTable<String>()
        let stale = table.issue("p")
        table.issue("p")
        let pending = table.reserve()
        let renewal = table.renew(stale)
        #expect(renewal == nil)
        let issued = table.issue("p", reserved: pending)
        #expect(issued != .superseded)
    }

    @Test("A second withdraw of an ended reservation doesn't drop a mark another reservation needs")
    func duplicateWithdrawalDoesNotClearAnotherReservationsMark() {
        var table = GenerationTable<String>()
        let withdrawn = table.reserve()
        table.withdraw(withdrawn)
        let pending = table.reserve()
        table.end(table.issue("p"))
        table.withdraw(withdrawn)
        let issued = table.issue("p", reserved: pending)
        #expect(issued == .superseded)
    }
}
