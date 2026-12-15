// Tests/SwiftStateTreeTransportTests/CanonicalRecipientOrderTests.swift

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// The session each frame went to, in send order: `s<n>` from the frame's target, nil for a
/// target that names no session.
private func sessionOrder(_ sent: [(target: String, data: Data)]) -> [String] {
    sent.compactMap { entry in
        entry.target.range(of: #"s[0-9]+"#, options: .regularExpression).map { String(entry.target[$0]) }
    }
}

/// Consecutive repeats collapsed: one entry per run of frames to the same session.
private func runs(_ order: [String]) -> [String] {
    order.reduce(into: [String]()) { result, session in
        if result.last != session { result.append(session) }
    }
}

@Suite("Sync and broadcast frames go to their recipients in a canonical order (#1105)")
struct CanonicalRecipientOrderTests {
    /// Five players joined out of order. The membership is a dictionary, so its iteration order
    /// follows the process's hash seed; the sync phase's recipients and a broadcast's expansion
    /// are sorted by player, then session, so every process sends in the same order.
    @Test("A sync and a broadcast event go to the joined sessions sorted by player, then session")
    func sendOrderIsCanonical() async throws {
        let run = await DirtyIdentityRun(envConfig: dirtyIdentityConfig(dirtyTracking: true), encoding: .json)
        for n in [5, 3, 1, 4, 2] { try await run.join(n) }
        let before = await run.transport.sent.count
        // A client event that changes broadcast state and emits a broadcast event, then a sync.
        try await run.step(1, title: "canonical")
        await run.sync()
        let after = Array(await run.transport.sent.dropFirst(before))
        let order = runs(sessionOrder(after))
        let canonical = ["s1", "s2", "s3", "s4", "s5"]
        #expect(!order.isEmpty, "no frame reached a session")
        #expect(order.count % canonical.count == 0, "the sessions' runs: \(order)")
        let rounds = stride(from: 0, to: order.count, by: canonical.count).map { Array(order[$0..<min($0 + canonical.count, order.count)]) }
        for round in rounds {
            #expect(round == canonical, "a send round out of canonical order: \(round); all runs: \(order)")
        }
    }
}
