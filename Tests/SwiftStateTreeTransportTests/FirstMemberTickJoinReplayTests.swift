// Tests/SwiftStateTreeTransportTests/FirstMemberTickJoinReplayTests.swift
//
// #954 5c (F1): on a tick land a join commits at the land's next tick, and a router join's
// session is admitted inside that tick turn's input phase. When it is the land's first member,
// the tick's own sync phase runs before the session's flip, in the same turn. This pins that a
// recording of that turn replays to the same sync output, field by field, including broadcast
// fields dirty tracking doesn't see (the verifier land's `box` and `fragile`).

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@Suite("The first member's join committed at a tick replays to its sync output (#954 5c)", .timeLimit(.minutes(1)))
struct FirstMemberTickJoinReplayTests {
    @Test("A router join of the land's first member, committed in a tick turn, replays equal", arguments: [InTurnEncoding.opcodeJsonArray, .messagepack])
    func firstMemberJoinAtATickReplaysEqual(encoding: InTurnEncoding) async throws {
        let f = await VerifierFixture.makeThroughRouter(encoding: encoding, rowAddressing: false)
        // The join completes at tick 0, the turn that admits its session and then flips it.
        try await f.join(1)
        await f.tick()
        let result = try await f.replay()
        #expect(result.syncOutput.verdict == .passed, "\(encoding): \(result.syncOutput.summary)")
        #expect(result.tickHashes == result.recordedStateHashes, "\(encoding): state hashes")
    }
}
