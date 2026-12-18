// Tests/SwiftStateTreeTransportTests/AdapterSessionsTests.swift
//
// AdapterSessions (#546 B3-1c PR 1, plan row R1): the model's membership answers every read as
// the actor's MembershipCoordinator did, over seeded random connects, joins, leaves, rollbacks,
// invalidations and slot releases; its inverse index (`sessionIDs(for:)`) equals the old
// filter-and-sort.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import Testing

private struct Rng: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("AdapterSessions: the model's membership reads as the coordinator's (#546 B3-1c PR 1, R1)")
struct AdapterSessionsTests {
    @Test("Seeded random operations: every read agrees with MembershipCoordinator's", arguments: 0..<20)
    func agreesWithCoordinator(seed: UInt64) {
        var rng = Rng(state: seed)
        var model = AdapterSessions()
        let old = MembershipCoordinator()
        let sessions = (0..<12).map { SessionID("s\($0)") }
        let players = (0..<5).map { PlayerID("p\($0)") }
        for step in 0..<500 {
            let s = sessions[Int.random(in: 0..<sessions.count, using: &rng)]
            let p = players[Int.random(in: 0..<players.count, using: &rng)]
            let ticket = SenderTicket.entry(Epoch(rawValue: UInt64.random(in: 1...3, using: &rng)))
            switch Int.random(in: 0..<7, using: &rng) {
            case 0:
                let c = ClientID("c-\(s.rawValue)")
                model.connectClient(s, c); old.connectClient(sessionID: s, clientID: c, authInfo: nil)
            case 1:
                let a = model.registerPlayer(s, p, ticket: ticket)
                let b = old.registerPlayer(sessionID: s, playerID: p, authInfo: nil, ticket: ticket)
                #expect(a == b, "seed \(seed) step \(step): registerPlayer stamp")
            case 2:
                model.unregisterSession(s); old.unregisterSession(sessionID: s)
            case 3:
                model.removeJoinedPlayer(s); old.removeJoinedPlayer(sessionID: s)
            case 4:
                model.invalidateMembership(s, p); old.invalidateMembership(sessionID: s, playerID: p)
            case 5:
                #expect(model.allocatePlayerSlot(accountKey: p.rawValue, for: p) == old.allocatePlayerSlot(accountKey: p.rawValue, for: p), "seed \(seed) step \(step): slot")
            default:
                model.releasePlayerSlot(p); old.releasePlayerSlot(playerID: p)
            }
            for s in sessions {
                #expect(model.playerID(for: s) == old.playerID(for: s))
                #expect(model.clientID(for: s) == old.clientID(for: s))
                #expect(model.admittedTicket(for: s) == old.admittedTicket(for: s))
                #expect(model.currentMembershipStamp(for: s) == old.currentMembershipStamp(for: s))
            }
            for p in players {
                #expect(model.sessionIDs(for: p) == old.sessionIDs(for: p), "seed \(seed) step \(step): sessionIDs(for: \(p))")
                #expect(model.currentMembershipStamp(for: p) == old.currentMembershipStamp(for: p))
                #expect(model.playerSlot(for: p) == old.getPlayerSlot(for: p))
            }
            #expect(model.allJoinedEntries().map(\.sessionID) == old.allJoinedEntries().map(\.sessionID), "seed \(seed) step \(step): joined order")
            #expect(Set(model.connectedSessions) == old.connectedSessions)
            #expect(Set(model.joinedSessions) == old.joinedSessions)
            #expect(model.membershipChangeCount == old.membershipEpoch, "seed \(seed) step \(step): change count")
        }
    }
}
