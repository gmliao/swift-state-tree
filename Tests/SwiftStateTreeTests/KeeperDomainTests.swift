// Tests/SwiftStateTreeTests/KeeperDomainTests.swift
//
// The land's actors share one turn domain (#1533, Notes/plans/2026-12-14-turn-execution-domain.md,
// PR 3): the keeper owns the `TurnDomain` whose executor it, its core and its adapter run on.
// What it relies on: two members that declare no executor of their own, the keeper's core (a
// `TurnActor`), a third actor that forwards the executor through the keeper existential (as the
// adapter does), and the keeper itself all share one executor, so `assumeIsolated` works from each
// to each, and an actor of another land's domain does not share it.

import Foundation
import SwiftStateTurns
import Testing

@testable import SwiftStateTree

/// A member that declares nothing about its executor: the conformance's default gives it.
private actor DomainLeft: DomainMember {
    nonisolated let domain: TurnDomain
    init(domain: TurnDomain) { self.domain = domain }
}

private actor DomainRight: DomainMember {
    nonisolated let domain: TurnDomain
    init(domain: TurnDomain) { self.domain = domain }
}

/// An actor that takes its executor through the keeper existential, as the transport adapter does.
private actor KeeperForwarder {
    private let keeper: any AdapterKeeperPort
    init(keeper: any AdapterKeeperPort) { self.keeper = keeper }
    nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }
}

/// `callee.assumeIsolated` made on `caller`'s executor.
private func cross(from caller: isolated any Actor, to callee: any Actor) -> Int {
    callee.assumeIsolated { _ in 1 }
}

private func makeKeeper() -> LandKeeper<RoutingPinState> { // keeper-entry: allow the test crosses between the keeper's own domain and core
    LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
}

@Suite("Keeper domain: the land's actors share one executor")
struct KeeperDomainTests {
    @Test("assumeIsolated works between every two of: two members, the core, a forwarder and the keeper")
    func everyPair() async throws {
        let keeper = makeKeeper()
        let core = try #require(keeper.liveTurns)
        let all: [any Actor] = [
            DomainLeft(domain: keeper.domain), DomainRight(domain: keeper.domain),
            KeeperForwarder(keeper: keeper), core, keeper,
        ]
        for caller in all {
            for callee in all {
                #expect(await cross(from: caller, to: callee) == 1, "\(type(of: caller)) to \(type(of: callee))")
            }
        }
    }

    @Test("The core runs in the keeper's domain, and two keepers have two domains")
    func domains() throws {
        let one = makeKeeper(), other = makeKeeper()
        #expect(try #require(one.liveTurns).domain === one.domain)
        #expect(one.domain !== other.domain)
    }

    /// An optimized build drops the precondition's message (#1742), so there the control carries
    /// the reason: the same child with the owner's own domain exits normally, and the foreign
    /// domain is the only difference between the two. What release can't tell apart: this
    /// precondition from another trap that only a foreign domain sets off.
    @Test("A core built with an owner and a domain takes them as one: another land's domain stops the process")
    func ownerAndDomainAreOne() async {
        await #expect(processExitsWith: .success, "control: the owner's own domain stopped the process") {
            let one = makeKeeper(), other = makeKeeper()
            let twin = await one.coreTwinForTesting()
            let same = LiveLandTurns(model: twin.model, behavior: twin.behavior, store: twin.store, owner: twin.owner, domain: one.domain)
            #expect(same.domain === one.domain && same.domain !== other.domain)
        }
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let one = makeKeeper(), other = makeKeeper()
            let twin = await one.coreTwinForTesting()
            _ = LiveLandTurns(model: twin.model, behavior: twin.behavior, store: twin.store, owner: twin.owner, domain: other.domain)
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #if DEBUG
        #expect(stderr.contains("the owner's domain is the core's"), "\(stderr)")
        #endif
    }

    @Test("A keeper of another land does not share the executor: assumeIsolated refuses it")
    func otherKeeperRefused() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let one = makeKeeper(), other = makeKeeper()
            _ = await cross(from: one, to: other)
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("Incorrect actor executor assumption"), "\(stderr)")
    }

    @Test("An actor of another land's domain does not share the executor: assumeIsolated refuses it")
    func otherDomainRefused() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let one = makeKeeper(), other = makeKeeper()
            _ = await cross(from: one, to: DomainLeft(domain: other.domain))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("Incorrect actor executor assumption"), "\(stderr)")
    }
}
