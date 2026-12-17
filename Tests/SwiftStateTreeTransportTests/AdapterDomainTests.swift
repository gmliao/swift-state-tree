// Tests/SwiftStateTreeTransportTests/AdapterDomainTests.swift
//
// The transport adapter shares the keeper's executor (#1533 PR 3, Notes/plans/2026-12-14-turn-execution-domain.md):
// `TransportAdapter.unownedExecutor` is the keeper's, so the keeper's turn can call it with
// `assumeIsolated`. With the REAL adapter (not a stand-in that forwards the same way), every two of
// {adapter, keeper, the keeper's core, a member of the keeper's domain} cross in both directions, and
// an adapter of another land's keeper does not share the executor.

import Foundation
import SwiftStateTurns
import Testing

@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct AdapterDomainState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

private actor AdapterDomainMember: DomainMember {
    nonisolated let domain: TurnDomain
    init(domain: TurnDomain) { self.domain = domain }
}

/// Synchronous test observations on the executor shared by the adapter and keeper.
func onAdapterDomain<A: Actor, R: Sendable>(_ actor: A, _ body: (isolated A) -> R) -> R {
    actor.assumeIsolated(body)
}

private func cross(from caller: isolated any Actor, to callee: any Actor) -> Int {
    onAdapterDomain(callee) { _ in 1 }
}

private func makeLand() -> (keeper: LandKeeper<AdapterDomainState>, adapter: TransportAdapter) {
    let definition = Land("adapter-domain", using: AdapterDomainState.self) {
        Rules { OnJoin { state, _ in state.joins += 1 } }
    }
    let keeper = LandKeeper(definition: definition, initialState: AdapterDomainState(), autoStartLoops: false) // keeper-entry: allow the test crosses between the keeper, its core and the real adapter
    return (keeper, TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "adapter-domain")) // keeper-entry: allow the test crosses between the keeper, its core and the real adapter; no join runs, so the join budget is not in play
}

@Suite("Adapter domain: the real adapter shares the keeper's executor")
struct AdapterDomainTests {
    @Test("assumeIsolated works between every two of: the adapter, the keeper, its core and a member of its domain")
    func everyPair() async throws {
        let (keeper, adapter) = makeLand()
        let all: [any Actor] = [adapter, keeper, try #require(keeper.liveTurns), AdapterDomainMember(domain: keeper.domain)]
        for caller in all {
            for callee in all {
                #expect(await cross(from: caller, to: callee) == 1, "\(type(of: caller)) to \(type(of: callee))")
            }
        }
    }

    @Test("An adapter of another land's keeper does not share the executor: assumeIsolated refuses it")
    func otherLandRefused() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let (one, _) = makeLand()
            let (_, other) = makeLand()
            _ = await cross(from: one, to: other)
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("Incorrect actor executor assumption"), "\(stderr)")
    }
}
