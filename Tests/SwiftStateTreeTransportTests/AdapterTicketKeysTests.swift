import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTurns
import Testing

// #1177: one key type per lifetime. A `Ticket` is typed by its key, so a table accepts exactly
// the tickets of its own key type; the adapter's session table and its action-response table
// each have one. The must-not-compile harness builds an external package and can't name a
// `package` type (Notes/solutions/2026-11-25-a-must-not-compile-pin-cannot-name-a-package-type.md),
// so the pin is here, on the types: the overload a table and a ticket select says whether the
// table's `ifCurrent` takes that ticket.

/// Selected when `ticket` is of `table`'s key type: `table.ifCurrent(ticket)` compiles.
private func takes<Key>(_ table: GenerationTable<Key>, _ ticket: Ticket<Key>) -> Bool {
    table.ifCurrent(ticket) { _ in true } ?? false
}

/// Selected otherwise: the two key types differ, and `table.ifCurrent(ticket)` doesn't compile.
private func takes<Key, Other>(_ table: GenerationTable<Key>, _ ticket: Ticket<Other>) -> Bool {
    false
}

@Suite("#1177: the adapter's ticket tables each have a key type of their own")
struct AdapterTicketKeysTests {
    @Test("A session ticket is not an action-response ticket: each table takes its own, and the other's is another type")
    func eachTableTakesItsOwnTickets() {
        let session = SessionID("s1")
        var sessions = GenerationTable<SessionLifeKey>()
        var responses = GenerationTable<ActionResponseKey>()
        let sessionTicket = sessions.issue(SessionLifeKey(session))
        let responseTicket = responses.issue(ActionResponseKey(session))

        // Positive controls: the same-key overload is selected, and the ticket is current.
        #expect(takes(sessions, sessionTicket))
        #expect(takes(responses, responseTicket))
        // The same session, the same epoch number, the other table: another type.
        #expect(sessionTicket.epoch == responseTicket.epoch)
        #expect(!takes(responses, sessionTicket))
        #expect(!takes(sessions, responseTicket))
        #expect(ObjectIdentifier(SessionTicket.self) != ObjectIdentifier(ActionResponseTicket.self))
    }

    @Test("A ticket prints as it did under a bare SessionID key")
    func aTicketPrintsTheSessionID() {
        var sessions = GenerationTable<SessionLifeKey>()
        var responses = GenerationTable<ActionResponseKey>()
        #expect(sessions.issue(SessionLifeKey(SessionID("s1"))).description == "s1@1")
        #expect(responses.issue(ActionResponseKey(SessionID("s1"))).description == "s1@1")
    }
}
