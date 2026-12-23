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

@Suite("A land failure during OnInitialize's resolvers, hosted (#955)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct InitializeResolversLandFailureHostedTests {
    @Test("A join admitted through the adapter and queued at a held initialization, and the session's disconnect queued behind it, both end once the land fails, while the resolver still runs: the join gets JoinError.landShuttingDown", .callsOnly("by mail the disconnect's end voids the join parked at the initialization gate, and its caller gets the stale answer; by mail: JoinInitializationGateTests › k0, k1"))
    func queuedJoinAndDisconnectEndAfterTheFailure() async throws {
        // Opened on every exit, after the asserts: the resolver returns only then.
        defer { HostedInitStuckResolver.gate.open() }
        let definition = Land("hosted-init-failure", using: HostedInitFailureState.self) {
            Rules {}
            Lifetime {
                OnInitialize().prepare { _, _ in HostedInitStuckResolver() } apply: { _, _, _ in }
            }
        }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on: the 30 s default would answer the join by the timeout")
        let transport = RecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: HostedInitFailureState())
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "hosted-init-failure")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        // The keeper's init starts the initialization; its resolver is held.
        #expect(await HostedInitStuckResolver.gate.waitForArrivals(1), "OnInitialize's resolver never ran")

        let session = SessionID("s1"), client = ClientID("c1")
        await adapter.onConnect(sessionID: session, clientID: client)
        let join = Task { () -> String in
            do {
                let result = try await adapter.admitJoin(
                    playerSession: PlayerSession(playerID: "p1", deviceID: "dev-c1", metadata: [:]),
                    clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
                return "returned \(String(describing: result))"
            } catch JoinError.landShuttingDown {
                return "landShuttingDown"
            } catch {
                return "threw \(error)"
            }
        }
        // The join waits for the initialization in the keeper, past its start's commit, so it
        // holds no lane (#546 B3-3d); the session's disconnect decides before the land fails
        // (#546 B3-1c PR 4 plan D7: the decision is the event, no `queued` hold).
        guard await withinHangBound({ _ = await keeper.waitForInitializationWaitersForTesting(1) }) else {
            Issue.record("the join never waited for the initialization")
            return
        }
        let disconnect = Task { await adapter.onDisconnect(sessionID: session, clientID: client) }
        let port = AdapterTestPort(adapter: adapter)
        guard await withinHangBound({ await port.waitForDisconnectsDecided(1) }) else {
            Issue.record("the disconnect never decided")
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
            Issue.record("the disconnect didn't end while OnInitialize's resolver was held")
            return
        }
        #expect(HostedInitStuckResolver.gate.arrivalCount == 1, "the resolver ran again")
    }
}

@PlainData
struct HostedInitHeldForMailResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = HostedInitFailureOutput
    static let gate = TestGate()
    func resolve(_ deps: NoServices) async throws -> HostedInitFailureOutput {
        await Self.gate.arrive()
        return HostedInitFailureOutput(value: 0)
    }
}

@Suite("A mailed join waits for the initialization as a waiter (#546 cut 1, 1c-3, C7)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct MailedJoinInitializationWaiterTests {
    /// C7 of the 1c-3 grouping: a join the adapter sends as mail while the initialization runs is
    /// counted as an initialization waiter, as a call's join is when it parks on `.initialized`,
    /// so a test that waits for N waiters sees it. Mutant: the keeper doesn't count a mailed
    /// join's begin (the wait never returns).
    @Test("a mailed join that begins while the initialization runs counts as its waiter, and joins once it ends")
    func mailedJoinCountsAsAWaiter() async throws {
        defer { HostedInitHeldForMailResolver.gate.open() }
        let definition = Land("mailed-init-waiter", using: HostedInitFailureState.self) {
            Rules {}
            Lifetime {
                OnInitialize().prepare { _, _ in HostedInitHeldForMailResolver() } apply: { _, _, _ in }
            }
        }
        let transport = RecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: HostedInitFailureState()) // keeper-entry: allow the keeper's initialization is held before any join, and the adapter is a mail one whatever the process runs
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "mailed-init-waiter", joinsThroughRouter: false, membershipChannel: .mail) // keeper-entry: allow join-budget a mail adapter whatever the process runs (the harness takes the channel from the process); the row's one join is answered when the initialization ends, long before a budget
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        #expect(await HostedInitHeldForMailResolver.gate.waitForArrivals(1), "OnInitialize's resolver never ran")

        let session = SessionID("s1"), client = ClientID("c1")
        await adapter.onConnect(sessionID: session, clientID: client)
        let join = Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p1", deviceID: "dev-c1", metadata: [:]),
                clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        let counted = await withinHangBound { _ = await keeper.waitForInitializationWaitersForTesting(1) }
        #expect(counted, "the mailed join wasn't counted as an initialization waiter")
        HostedInitHeldForMailResolver.gate.open()
        let joined = try await join.value
        #expect(joined?.playerID == PlayerID("p1"), "the join didn't join once the initialization ended: \(String(describing: joined))")
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }
}
