// Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
//
// The takeover's handoff (#1097 §4.6): a rejoin of a joined player kicks the old session, and
// the rejoin's OnJoin resolver reads what the old session's OnLeave resolver saved. The old
// session's leave completes, its save included, before the new session reads: a session
// handoff drains the old owner's writes before the new owner reads. A regression guard for
// #1097 step 6, which merges CanJoin and OnJoin and moves the join's resolvers: it must stay
// green there. The save is held on a `TestGate`, never by timing.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct HandoffState: StateNodeProtocol {
    /// What each join's OnJoin loaded from the store, "<player>:<client>=<value>", in order.
    @Sync(.broadcast)
    var loaded: [String] = []

    public init() {}
}

@PlainData
struct HandoffValue: ResolverOutput {
    let value: String
}

/// One land's fake store: the OnLeave resolver's save waits on `gate`, then writes; the OnJoin
/// resolver reads, logs what it read, then arrives at `loads` (open: it only counts the reads).
/// Keyed by the land's ID, so each test has its own.
private final class HandoffStore: @unchecked Sendable {
    let gate = TestGate()
    let loads: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()
    private let lock = NSLock()
    private var saved: [String: String] = [:]
    private var readLog: [String] = []

    func save(_ player: String, _ value: String) { lock.withLock { saved[player] = value } }

    func load(_ player: String, by client: String) -> String {
        lock.withLock {
            let value = saved[player] ?? "none"
            readLog.append("\(player):\(client)=\(value)")
            return value
        }
    }

    var reads: [String] { lock.withLock { readLog } }
}

private enum HandoffStores {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stores: [String: HandoffStore] = [:]

    static func store(for landID: String) -> HandoffStore {
        lock.withLock {
            if let store = stores[landID] { return store }
            let store = HandoffStore()
            stores[landID] = store
            return store
        }
    }
}

/// The old session's save: held on the gate, then writes the leaving session's mark.
struct HandoffSaveResolver: ContextResolver {
    typealias Output = HandoffValue

    static func resolve(ctx: ResolverContext) async throws -> HandoffValue {
        let store = HandoffStores.store(for: ctx.landID)
        await store.gate.arrive()
        let mark = "saved-by-\(ctx.clientID.rawValue)"
        store.save(ctx.playerID.rawValue, mark)
        return HandoffValue(value: mark)
    }
}

/// The new session's load: reads the store as it stands when the resolver runs.
struct HandoffLoadResolver: ContextResolver {
    typealias Output = HandoffValue

    static func resolve(ctx: ResolverContext) async throws -> HandoffValue {
        let store = HandoffStores.store(for: ctx.landID)
        let value = store.load(ctx.playerID.rawValue, by: ctx.clientID.rawValue)
        await store.loads.arrive()
        return HandoffValue(value: value)
    }
}

private func makeHandoffDefinition(tick: Bool) -> LandDefinition<HandoffState> {
    Land("takeover-handoff-test", using: HandoffState.self) {
        Rules {
            OnJoin(resolvers: HandoffLoadResolver.self) { state, loaded, ctx in
                state.loaded.append("\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)=\(loaded?.value ?? "missing")")
            }
            OnLeave(resolvers: HandoffSaveResolver.self) { _, _, _ in }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    }
}

private func joinAs(_ keeper: LandKeeper<HandoffState>, _ player: String, client: String) async throws {
    let decision = try await keeper.join(
        session: PlayerSession(playerID: player),
        clientID: ClientID(client),
        sessionID: SessionID(client),
        services: LandServices()
    )
    guard case .allow = decision else {
        Issue.record("the join of \(player) as \(client) was denied")
        return
    }
}

@Suite("A takeover's rejoin reads what the old session's leave saved (#1097 §4.6)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct TakeoverHandoffTests {
    @Test("the rejoin's OnJoin resolver reads the old session's save, and its OnJoin sees it", arguments: [false, true])
    func rejoinReadsTheOldSessionsSave(tick: Bool) async throws {
        let landID = "takeover-handoff:\(tick ? "tick" : "tickless"):\(UUID().uuidString)"
        let keeper = LandKeeper<HandoffState>(
            definition: makeHandoffDefinition(tick: tick),
            initialState: HandoffState(),
            autoStartLoops: false,
            landID: landID
        )
        let store = HandoffStores.store(for: landID)
        defer { store.gate.open() }

        try await joinAs(keeper, "p1", client: "a")
        if tick { await keeper.stepTickOnce() }
        #expect(await keeper.currentState().loaded == ["p1:a=none"])

        // The rejoin kicks session a; a's save is held in its OnLeave resolver. The kick's leave
        // starts in the rejoin's step, so the rejoin's state is settled once the save arrives.
        let rejoin = Task { try await joinAs(keeper, "p1", client: "b") }
        #expect(await store.gate.waitForArrivals(1), "the old session's save is held in its OnLeave resolver")
        let insertedEarly = await keeper.playerCount() != 0
        #expect(!insertedEarly, "the rejoin was admitted before the old session's leave completed")
        if insertedEarly {
            // The rejoin went on without the leave, and its OnJoin load was requested in the same
            // step: wait for that read, so the stale value it took is what the checks below see.
            #expect(await store.loads.waitForArrivals(2))
        }

        store.gate.open()
        guard await withinHangBound({ _ = try? await rejoin.value }) else {
            Issue.record("the rejoin never returned after the old session's save was released")
            return
        }
        try await rejoin.value
        if tick { await keeper.stepTickOnce() }

        #expect(store.reads == ["p1:a=none", "p1:b=saved-by-a"])
        #expect(await keeper.currentState().loaded == ["p1:a=none", "p1:b=saved-by-a"])
    }
}
