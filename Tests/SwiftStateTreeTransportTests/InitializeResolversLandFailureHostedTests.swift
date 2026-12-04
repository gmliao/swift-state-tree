// Tests/SwiftStateTreeTransportTests/InitializeResolversLandFailureHostedTests.swift
//
// #955, hosted: with the init deadline off, a join admitted through the adapter and queued at a land's initialization
// holds the adapter's membership queue while OnInitialize's resolver runs. A land failure
// during that resolver must end the join's wait, and so free the queue for the session's
// disconnect behind it, even when the resolver never returns.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct HostedInitFailureState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@PlainData
struct HostedInitFailureOutput: ResolverOutput {
    let value: Int
}

/// Never returns, and ignores cancellation, until the test's gate opens.
@PlainData
struct HostedInitStuckResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = HostedInitFailureOutput
    static let gate = TestGate()
    func resolve(_ deps: NoServices) async throws -> HostedInitFailureOutput {
        await Self.gate.arrive()
        return HostedInitFailureOutput(value: 0)
    }
}

@Suite("A land failure during OnInitialize's resolvers, hosted (#955)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct InitializeResolversLandFailureHostedTests {
    // `.actorPath`: `waitForInitializationWaitersForTesting` counts the actor's initialization waiters.
    @Test("A join admitted through the adapter and queued at a held initialization, and the session's disconnect queued behind it, both end once the land fails, while the resolver still runs: the join gets JoinError.landShuttingDown", .actorPath)
    func queuedJoinAndDisconnectEndAfterTheFailure() async throws {
        // Opened on every exit, after the asserts: the resolver returns only then.
        defer { HostedInitStuckResolver.gate.open() }
        let definition = Land("hosted-init-failure", using: HostedInitFailureState.self) {
            Rules {}
            Lifetime {
                OnInitialize(resolvers: { _, _ in HostedInitStuckResolver() }) { _, _, _ in }
            }
        }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on: the 30 s default would answer the join by the timeout")
        let transport = RecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: HostedInitFailureState())
        let adapter = TransportAdapter<HostedInitFailureState>(keeper: keeper, transport: transport, landID: "hosted-init-failure")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        // The keeper's init starts the initialization; its resolver is held.
        #expect(await HostedInitStuckResolver.gate.waitForArrivals(1), "OnInitialize's resolver never ran")

        let session = SessionID("s1"), client = ClientID("c1")
        await adapter.onConnect(sessionID: session, clientID: client)
        // Every membership operation from here counts its arrival in the queue (the gate is
        // open, so none waits): the join first, then the disconnect.
        let queued = TestGate()
        queued.open()
        await adapter.installHolds(HoldRegistry.at(.membershipQueued) { await queued.arrive() })
        let join = Task { () -> String in
            do {
                let result = try await adapter.admitJoin(
                    playerSession: PlayerSession(playerID: "p1", deviceID: "dev-c1", metadata: [:]),
                    clientID: client, sessionID: session, authInfo: nil
                )
                return "returned \(String(describing: result))"
            } catch JoinError.landShuttingDown {
                return "landShuttingDown"
            } catch {
                return "threw \(error)"
            }
        }
        // The join holds the membership queue, waiting for the initialization; the session's
        // disconnect queues behind it before the land fails.
        #expect(await keeper.waitForInitializationWaitersForTesting(1), "the join never waited for the initialization")
        #expect(queued.arrivalCount == 1, "the join isn't the queue's only operation: \(queued.arrivalCount)")
        let disconnect = Task { await adapter.onDisconnect(sessionID: session, clientID: client) }
        guard await queued.waitForArrivals(2) else {
            Issue.record("the disconnect never queued behind the join")
            return
        }

        await keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "#955 hosted", position: LandFailurePosition(stage: .syncPhase)))
        #expect(await keeper.waitForFailureForTesting(), "the failure didn't end the land")
        // Bounded on an event each task's end appends: neither task returns on a cancel, so a
        // task-group bound would wait for the hang (Notes/solutions/2026-11-17-a-hang-guard-in-a-task-group-waits-for-the-hang.md).
        let ended = EventLog()
        Task { _ = await join.value; ended.append("join") }
        Task { await disconnect.value; ended.append("disconnect") }
        guard await ended.waitFor("join") else {
            Issue.record("the queued join wasn't answered while OnInitialize's resolver was held")
            return
        }
        let joined = await join.value
        #expect(joined == "landShuttingDown", "a join on a failed land: \(joined)")
        guard await ended.waitFor("disconnect") else {
            Issue.record("the disconnect queued behind the join didn't end while OnInitialize's resolver was held")
            return
        }
        #expect(HostedInitStuckResolver.gate.arrivalCount == 1, "the resolver ran again")
    }
}
