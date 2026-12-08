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
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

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

@Suite("A takeover's rejoin reads what the old session's leave saved (#1097 §4.6)", .timeLimit(.minutes(1)))
struct TakeoverHandoffTests {
    /// Driven through the keeper's test harness (#1136): the old session's save is held on a
    /// harness hold, the land settles with it parked, and ticks are stepped only at settled
    /// points, so the test names no tick count of its own.
    @Test("the rejoin's OnJoin resolver reads the old session's save, and its OnJoin sees it", arguments: [false, true])
    func rejoinReadsTheOldSessionsSave(tick: Bool) async throws {
        let landID = "takeover-handoff:\(tick ? "tick" : "tickless"):\(UUID().uuidString)"
        let land = try await KeeperTestHarness(makeHandoffDefinition(tick: tick), initialState: HandoffState(), landID: landID)
        let store = HandoffStores.store(for: landID)
        store.gate.open()

        try await land.join("p1", client: "a")
        try await land.advance(until: "p1's load as a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }

        // The rejoin kicks session a, whose save parks on the hold before it writes.
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "b")
        #expect(try await land.state.loaded == ["p1:a=none"])
        #expect(await land.keeper.playerCount() == 0, "the rejoin was admitted before the old session's leave completed")
        #expect(store.reads == ["p1:a=none"], "the rejoin read the store before the old session saved")
        #expect(!rejoin.isEnded)

        await land.release(.onLeave)
        _ = try await land.reply(of: rejoin, within: .ticks(4))
        try await land.advance(until: "p1's load as b", within: .ticks(2)) { $0.loaded.count == 2 }

        #expect(store.reads == ["p1:a=none", "p1:b=saved-by-a"])
        #expect(try await land.state.loaded == ["p1:a=none", "p1:b=saved-by-a"])
        try await land.finish()
    }
}
