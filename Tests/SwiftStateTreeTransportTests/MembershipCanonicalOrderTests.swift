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

/// #546 B3-1c PR 4 plan D15: a disconnect's dropped player events are counted at the player's
/// version its end captured, before the invalidate. A player with two sessions can't be built
/// through joins (a second join supersedes the first), so the state is built in `AdapterSessions`
/// directly, with the queue as `EventSendingPipeline` stamps it. The row pins the count's helper,
/// not its call: `startDisconnect` passing a live version stays green here.
@Suite("Disconnect dropped player events (D15)")
struct DisconnectDroppedPlayerEventsTests {
    @Test("D15: counted at the captured version with a surviving member; the live version counts none")
    func countedAtTheCapturedVersion() throws {
        var membership = AdapterSessions()
        let player = PlayerID("p"), other = PlayerID("q")
        _ = membership.registerPlayer(SessionID("s1"), player, ticket: .unfenced)
        _ = membership.registerPlayer(SessionID("s2"), player, ticket: .unfenced)
        _ = membership.registerPlayer(SessionID("s3"), other, ticket: .unfenced)
        var events = PendingEventManager()
        for _ in 0..<2 {
            events.queueTargeted(target: .player(player), body: .nil, stamp: membership.currentMembershipStamp(for: player))
        }
        events.queueTargeted(target: .player(other), body: .nil, stamp: membership.currentMembershipStamp(for: other))
        let oldVersion = try #require(membership.currentMembershipStamp(for: player)?.version)

        let ended = membership.endSession(SessionID("s1"), generation: nil, marksAttemptLeft: true)
        let facts = try #require(ended)
        #expect(facts.playerVersion == oldVersion, "the end captured another version")
        #expect(membership.sessionIDs(for: player).map(\.rawValue) == ["s2"], "control: s2 survives")
        let liveVersion = try #require(membership.currentMembershipStamp(for: player)?.version)
        #expect(liveVersion != oldVersion, "control: the invalidate moved the version on")

        // An event queued after the end, at the new stamp, isn't one the end dropped.
        events.queueTargeted(target: .player(player), body: .nil, stamp: membership.currentMembershipStamp(for: player))
        #expect(TransportAdapter.droppedPlayerEvents(events, of: player, at: facts.playerVersion) == 2)
        #expect(TransportAdapter.droppedPlayerEvents(events, of: player, at: liveVersion) == 1,
                "control: the live version counts only the event queued after the end")
        #expect(TransportAdapter.droppedPlayerEvents(events, of: player, at: nil) == 0)
    }
}
