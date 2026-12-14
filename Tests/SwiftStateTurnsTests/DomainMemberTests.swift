// Tests/SwiftStateTurnsTests/DomainMemberTests.swift
//
// A turn domain owns one serial executor, and its members take it from the conformance (#1533,
// Notes/plans/2026-12-14-turn-execution-domain.md, PR 2). What PR 3 relies on: a member that
// declares no executor of its own runs on the domain's, the same `UnownedSerialExecutor` value
// the domain's own default actor executor gives, so `assumeIsolated` between two members works
// in both directions, and a member of another domain does not share it.

import Foundation
import SwiftStateTurns
import Testing

/// A member that declares nothing but its domain: the executor comes from the extension default.
private actor Left: DomainMember {
    nonisolated let domain: TurnDomain
    private var count = 0
    init(domain: TurnDomain) { self.domain = domain }

    func bump() -> Int { count += 1; return count }
    func callRight(_ right: Right) -> Int { right.assumeIsolated { $0.bump() } }
}

private actor Right: DomainMember {
    nonisolated let domain: TurnDomain
    private var count = 0
    init(domain: TurnDomain) { self.domain = domain }

    func bump() -> Int { count += 1; return count }
    func callLeft(_ left: Left) -> Int { left.assumeIsolated { $0.bump() } }
}

/// A member that is also a `TurnActor`: the executor is the domain's, the core is its own.
private actor TurnMember: TurnActor, DomainMember {
    let core: TurnCore<DemoMachine>
    nonisolated let domain: TurnDomain
    init(domain: TurnDomain) {
        self.core = TurnCore(DemoMachine(), queueLimit: 16, maxReleasesPerBatch: 8, clock: TestClock(fixture: Fixture()))
        self.domain = domain
    }

    @concurrent nonisolated func perform(_ effect: DemoMachine.Effect) async -> DemoMachine.Input? { nil }
    func flush(_ outputs: consuming [Int]) {}
    func callLeft(_ left: Left) -> Int { left.assumeIsolated { $0.bump() } }
}

/// An executor's identity, as its bytes: `UnownedSerialExecutor` has no `==`.
private func bytes(_ executor: UnownedSerialExecutor) -> [UInt8] {
    withUnsafeBytes(of: executor) { Array($0) }
}

@Suite("Turn domain: members share the domain's executor")
struct DomainMemberTests {
    @Test("A member's executor is the domain's, the same value, with no declaration of its own")
    func executorIsTheDomains() {
        let domain = TurnDomain()
        let left = Left(domain: domain), right = Right(domain: domain), turn = TurnMember(domain: domain)
        let expected = bytes(domain.unownedExecutor)
        #expect(bytes(left.unownedExecutor) == expected)
        #expect(bytes(right.unownedExecutor) == expected)
        #expect(bytes(turn.unownedExecutor) == expected)
        #expect(left.domain === domain)
    }

    @Test("Two domains have two executors")
    func domainsDiffer() {
        let one = TurnDomain(), other = TurnDomain()
        #expect(bytes(Left(domain: one).unownedExecutor) != bytes(Left(domain: other).unownedExecutor))
    }

    @Test("assumeIsolated between members of one domain works in both directions, and with a TurnActor")
    func assumeIsolatedBothWays() async {
        let domain = TurnDomain()
        let left = Left(domain: domain), right = Right(domain: domain), turn = TurnMember(domain: domain)
        #expect(await right.callLeft(left) == 1)
        #expect(await left.callRight(right) == 1)
        #expect(await right.callLeft(left) == 2)
        #expect(await turn.callLeft(left) == 3)
        #expect(await left.callRight(right) == 2)
    }

    @Test("A member of another domain does not share the executor: assumeIsolated refuses it")
    func otherDomainRefused() async {
        await #expect(processExitsWith: .failure) {
            let one = TurnDomain(), other = TurnDomain()
            let left = Left(domain: one), right = Right(domain: other)
            _ = await right.callLeft(left)
        }
    }
}
