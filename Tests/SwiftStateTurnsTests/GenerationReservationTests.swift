// GenerationTable's two-step issue: `reserve()` before the await that finds the key,
// `issue(_:reserved:)` after it. Two attempts at one key: the later-started one wins, whatever
// order their keys arrive in (D55, #1190).

import SwiftStateTurns
import Testing

@Suite("GenerationTable reservations")
struct GenerationReservationTests {
    private func ticket(_ issued: ReservedIssue<String>) -> Ticket<String>? {
        if case .current(let ticket) = issued { return ticket }
        return nil
    }

    @Test("The later-started attempt wins whatever order the two resolve in", arguments: [false, true])
    func laterStartedWins(earlierResolvesFirst: Bool) throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        let winner: Ticket<String>
        if earlierResolvesFirst {
            let firstIssue = table.issue("p", reserved: older)
            let first = try #require(ticket(firstIssue))
            let second = table.issue("p", reserved: newer)
            winner = try #require(ticket(second))
            #expect(!table.isCurrent(first))
        } else {
            let first = table.issue("p", reserved: newer)
            winner = try #require(ticket(first))
            let second = table.issue("p", reserved: older)
            #expect(second == .superseded)
        }
        #expect(table.isCurrent(winner))
        #expect(table.ticket(for: "p") == winner)
        #expect(winner.epoch == newer.epoch)
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("canIssue answers as issue(_:reserved:) would, and changes nothing (#954 D55)")
    func canIssueAgreesWithIssue() throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        #expect(table.canIssue("p", reserved: older))
        #expect(table.canIssue("p", reserved: newer))
        // The newer is issued; the older can't be any more, also after p's generation ends.
        _ = try #require(ticket(table.issue("p", reserved: newer)))
        #expect(!table.canIssue("p", reserved: newer), "an issued reservation has ended")
        table.end("p")
        #expect(!table.canIssue("p", reserved: older))
        #expect(table.canIssue("q", reserved: older), "another key is free")
        #expect(table.reservationCounts == (outstanding: 1, marks: 1), "the check ended nothing")
        #expect(table.issue("p", reserved: older) == .superseded)
        // A withdrawn reservation can't be issued.
        let third = table.reserve()
        table.withdraw(third)
        #expect(!table.canIssue("r", reserved: third))
        #expect(table.issue("r", reserved: third) == .superseded)
    }

    @Test("A superseded issue leaves the current ticket alone, also one renewed from it")
    func supersededLeavesCurrentAlone() throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        let issued = table.issue("p", reserved: newer)
        let current = try #require(ticket(issued))
        let renewal = table.renew(current)
        let renewed = try #require(renewal)
        let late = table.issue("p", reserved: older)
        #expect(late == .superseded)
        #expect(table.isCurrent(renewed))
        #expect(table.resolve(current) == renewed)
        #expect(table.ifCurrent(renewed) { _ in true } == true)
    }

    @Test("After a supersede the winner's end(ticket) ends it; the loser has no ticket to end anything with")
    func endAfterSupersede() throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        let issued = table.issue("p", reserved: newer)
        let winner = try #require(ticket(issued))
        let late = table.issue("p", reserved: older)
        #expect(late == .superseded)
        let ended = table.end(winner)
        #expect(ended)
        #expect(table.ticket(for: "p") == nil)
        let endedAgain = table.end(winner)
        #expect(!endedAgain)
    }

    @Test("An issue after the reservation, plain or reserved, supersedes it; one before it doesn't")
    func plainIssueOrdersWithReservations() throws {
        var table = GenerationTable<String>()
        let before = table.issue("p")
        let reservation = table.reserve()
        let after = table.issue("q")
        let issued = table.issue("p", reserved: reservation)
        let taken = try #require(ticket(issued))
        #expect(!table.isCurrent(before))
        #expect(table.isCurrent(taken))
        let next = table.reserve()
        let replacing = table.issue("q", reserved: next)
        #expect(replacing != .superseded)
        #expect(!table.isCurrent(after))

        let late = table.reserve()
        let plain = table.issue("r")
        let refused = table.issue("r", reserved: late)
        #expect(refused == .superseded)
        #expect(table.isCurrent(plain))
    }

    @Test("A reserved issue that wins drops the key's renewed lineage, as a plain issue does")
    func reservedIssueDropsRenewedLineage() throws {
        var table = GenerationTable<String>()
        let first = table.issue("p")
        let renewal = table.renew(first)
        let renewed = try #require(renewal)
        let reservation = table.reserve()
        let issued = table.issue("p", reserved: reservation)
        let taken = try #require(ticket(issued))
        #expect(table.resolve(first) == nil)
        #expect(table.resolve(renewed) == nil)
        #expect(table.resolve(taken) == taken)
    }

    @Test("An attempt older than its key's latest issue is refused, also after that issue's generation ended (A starts, B starts, B joins and leaves, A resolves)")
    func olderAttemptRefusedAfterTheNewerEnded() throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        let newer = table.reserve()
        let issued = table.issue("p", reserved: newer)
        let winner = try #require(ticket(issued))
        let ended = table.end(winner)
        #expect(ended)
        let late = table.issue("p", reserved: older)
        #expect(late == .superseded)
        #expect(table.ticket(for: "p") == nil)
        // The refused reservation ended too.
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("A plain issue or a renewal after the reservation, ended since, also refuses it", arguments: [false, true])
    func plainIssueEndedSinceRefuses(renews: Bool) throws {
        var table = GenerationTable<String>()
        // The renewal's generation was issued before the reservation; only the renewal is after it.
        let base = renews ? table.issue("p") : nil
        let older = table.reserve()
        if let base {
            let renewal = table.renew(base)
            _ = try #require(renewal)
        } else {
            table.issue("p")
        }
        table.end("p")
        let late = table.issue("p", reserved: older)
        #expect(late == .superseded)
    }

    @Test("A key issued before the reservation, and ended, takes it")
    func endedBeforeTheReservationTakesIt() throws {
        var table = GenerationTable<String>()
        let before = table.issue("p")
        table.end("p")
        let reservation = table.reserve()
        let issued = table.issue("p", reserved: reservation)
        let taken = try #require(ticket(issued))
        #expect(table.isCurrent(taken))
        #expect(!table.isCurrent(before))
    }

    @Test("The marks go once no older reservation is outstanding, issued or withdrawn last: nothing grows per key", arguments: [false, true])
    func marksDropWithTheLastOlderReservation(withdrawsLast: Bool) throws {
        var table = GenerationTable<String>()
        let older = table.reserve()
        for n in 0 ..< 10 {
            let ticket = table.issue("k\(n)")
            table.end(ticket)
        }
        #expect(table.reservationCounts == (outstanding: 1, marks: 10))
        if withdrawsLast {
            table.withdraw(older)
        } else {
            let issued = table.issue("other", reserved: older)
            #expect(issued != .superseded)
        }
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
        // With nothing outstanding, issues leave no mark.
        table.issue("k0")
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("Ending the oldest reservation drops only the marks no remaining reservation is older than, and keeps the ones that still refuse")
    func marksPrunedToTheOldestOutstanding() throws {
        var table = GenerationTable<String>()
        let first = table.reserve()
        table.issue("a")
        let second = table.reserve()
        table.issue("b")
        let third = table.reserve()
        #expect(table.reservationCounts == (outstanding: 3, marks: 2))
        table.withdraw(first)
        #expect(table.reservationCounts == (outstanding: 2, marks: 1))
        // `b`'s mark, kept, still refuses the reservation taken before it; `a`'s, dropped, refused
        // nothing still outstanding.
        let lateB = table.issue("b", reserved: second)
        #expect(lateB == .superseded)
        let lateA = table.issue("a", reserved: third)
        #expect(lateA != .superseded)
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("A reservation ends once: withdrawing an issued or withdrawn one does nothing, and issuing an ended one is superseded")
    func aReservationEndsOnce() throws {
        var table = GenerationTable<String>()
        let reservation = table.reserve()
        let issued = table.issue("p", reserved: reservation)
        let taken = try #require(ticket(issued))
        table.withdraw(reservation)
        #expect(table.isCurrent(taken))
        let again = table.issue("q", reserved: reservation)
        #expect(again == .superseded)
        #expect(table.ticket(for: "q") == nil)

        let withdrawn = table.reserve()
        table.withdraw(withdrawn)
        table.withdraw(withdrawn)
        let afterWithdraw = table.issue("r", reserved: withdrawn)
        #expect(afterWithdraw == .superseded)
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }

    @Test("endAll supersedes every reservation taken before it; one taken after it is issued")
    func endAllSupersedesEarlierReservations() throws {
        var table = GenerationTable<String>()
        let before = table.reserve()
        let other = table.reserve()
        let otherIssue = table.issue("q", reserved: other)
        let held = try #require(ticket(otherIssue))
        table.endAll()
        // The fence ends every outstanding reservation, and keeps no mark.
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
        #expect(!table.isCurrent(held))
        let refused = table.issue("p", reserved: before)
        #expect(refused == .superseded)
        #expect(table.ticket(for: "p") == nil)
        let fresh = table.reserve()
        let freshIssue = table.issue("p", reserved: fresh)
        let after = try #require(ticket(freshIssue))
        #expect(table.isCurrent(after))
    }

    @Test("A reservation withdrawn unissued leaves nothing behind: other keys and later reservations go on as without it")
    func withdrawnReservation() throws {
        var table = GenerationTable<String>()
        let unused = table.reserve()
        let current = table.issue("p")
        table.withdraw(unused)
        let reservation = table.reserve()
        let issued = table.issue("p", reserved: reservation)
        let later = try #require(ticket(issued))
        #expect(!table.isCurrent(current))
        #expect(table.isCurrent(later))
        #expect(table.reservationCounts == (outstanding: 0, marks: 0))
    }
}
