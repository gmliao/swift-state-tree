// Tests/SwiftStateTreeTransportTests/MembershipCanonicalOrderTests.swift
//
// #1580: a player's sessions (a `.player` target's expansion, a supersede's closes) and a
// client's session came out of the membership dictionary in its per-process order, which follows
// the hash seed. Several sessions under one player or client (#531) then reached the wire in a
// different order in each process. Both lookups answer in session-ID order now. Run the rows in
// separate processes: one process has one seed.

import Testing
@testable import SwiftStateTreeTransport
import SwiftStateTree

@Suite("Membership lookups answer in session-ID order (#1580)")
struct MembershipCanonicalOrderTests {
    private let registerOrder = [5, 3, 1, 4, 2]

    @Test("a player's sessions come back sorted by session ID")
    func playerSessionsAreSorted() {
        var membership = AdapterSessions()
        let player = PlayerID("p")
        for n in registerOrder {
            _ = membership.registerPlayer(SessionID("s\(n)"), player, ticket: .unfenced)
        }
        #expect(membership.sessionIDs(for: player).map(\.rawValue) == ["s1", "s2", "s3", "s4", "s5"])
    }

    @Test("a client with several sessions answers its lowest session ID")
    func clientSessionIsTheLowest() {
        var membership = AdapterSessions()
        let client = ClientID("c")
        for n in registerOrder {
            membership.registerClient(SessionID("s\(n)"), client)
        }
        #expect(membership.sessionID(for: client)?.rawValue == "s1")
    }
}
