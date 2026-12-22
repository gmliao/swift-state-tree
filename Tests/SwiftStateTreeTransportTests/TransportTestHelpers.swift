// Tests/SwiftStateTreeTransportTests/TransportTestHelpers.swift

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// Attaches `adapter` to `keeper` as a host does. A keeper's transport is attached once
/// (#1522): a later call (a second join of the same fixture) is refused `.alreadyAttached` and
/// changes nothing, so no identity check is needed here.
func bindKeeperOnce<State: StateNodeProtocol>(_ keeper: LandKeeper<State>, to adapter: TransportAdapter) async {
    _ = await keeper.attachTransport(adapter)
}

/// The router's join, without the router: the adapter's in-turn join (#69) with a JoinResponse
/// builder, so the join completes at its flip with its JoinResponse and firstSync. The keeper
/// needs the adapter as its transport.
func simulateRouterJoin<State: StateNodeProtocol>(
    adapter: TransportAdapter,
    keeper: LandKeeper<State>,
    sessionID: SessionID,
    clientID: ClientID,
    playerID: PlayerID,
    authInfo: AuthenticatedInfo? = nil) async throws {
    let playerSession = PlayerSession(
        playerID: playerID.rawValue,
        deviceID: "dev-mock-\(playerID.rawValue)",
        metadata: authInfo?.metadata ?? [:],
        // As the adapter does (#1097 step 6): verified only with authentication. A test that
        // takes over by name without it opts its land in.
        isVerified: authInfo != nil
    )
    // The in-turn join needs the keeper's transport to be this adapter (the keeper admits in its
    // join's step only then), as a host binds it. `runsSyncPhaseInTurn` is the adapter's side
    // and is true before the keeper's binding, so bind it here, once.
    await bindKeeperOnce(keeper, to: adapter)
    let builder = testJoinResponseBuilder(landID: await adapter.landIDForOutbound)
    // On a tick land the join completes at the next tick (#954 5c): step ticks at settled
    // points until it is answered.
    let result = try await joinSteppingTicksOnTickLand(keeper) {
        try await adapter.performJoin( // keeper-entry: allow the shared in-turn join
            playerSession: playerSession, clientID: clientID, sessionID: sessionID, authInfo: authInfo,
            joinResponse: builder
        )
    }
    guard let joined = result else {
        throw NSError(domain: "TestError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Join denied"])
    }
    // Loud, not silent: a join that fell back to the not-in-turn path would still answer.
    // The adapter's outbound writer sends asynchronously; let firstSync reach the transport:
    // woken by the writer's consumer, not polled (#458).
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
}

/// Holds one sync in flight at an adapter hold point, such as an in-turn settle's
/// `.settleBeforePublish` (after its keeper job, before it publishes).
///
/// Replaces holding the transport's `sendBatch`: with the outbound writer (#60) the cycle no
/// longer awaits the transport, so a blocked transport does not keep a cycle in flight.
final class SyncHold: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var held: CheckedContinuation<Void, Never>?

    /// Installs the hold on `adapter` at `point`; it only acts once armed.
    func install(
        on adapter: TransportAdapter,
        at point: TransportAdapterHoldPoint
    ) async {
        await adapter.installHolds(HoldRegistry.at(point) { [self] in await self.holdIfArmed() })
    }

    /// The next cycle that reaches the hold point waits there until `release()`.
    func arm() {
        lock.lock(); defer { lock.unlock() }
        armed = true
    }

    var isHeld: Bool {
        lock.lock(); defer { lock.unlock() }
        return held != nil
    }

    /// Lets the held cycle continue. With no cycle held, disarms the hold instead. Arming again
    /// before releasing a held cycle holds the next cycle that reaches the hold point.
    func release() {
        lock.lock()
        let continuation = held
        held = nil
        if continuation == nil { armed = false }
        lock.unlock()
        continuation?.resume()
    }

    private func holdIfArmed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            guard armed else {
                lock.unlock()
                continuation.resume()
                return
            }
            armed = false
            held = continuation
            lock.unlock()
        }
    }
}

/// The membership items holding a place on the adapter's lanes, as events (#546 B3-1c PR 4, plan
/// D7): the flows' `queued` hold is gone, so a test waits on the lane snapshot instead, re-checked
/// at each of the core's segment ends. `waitForArrivals(n)`: at least `n` distinct items own or
/// queue on a lane; true once they do, false at the hang bound. A count of places, not of
/// arrivals: a row reads it while a predecessor holds its lane, so no item leaves in between.
struct LanePlaces: Sendable {
    let adapter: TransportAdapter

    static func count(_ lanes: MembershipLanesSnapshot) -> Int {
        var ids = Set<UInt64>()
        for lane in lanes.sessions.values + [lanes.land] { // unordered: into-set-or-dict
            switch lane.owner {
            case .item(let id)?, .leaving(let id)?: ids.insert(id)
            case nil: break
            }
            ids.formUnion(lane.queue)
        }
        return ids.count
    }

    func waitForArrivals(_ count: Int) async -> Bool {
        let port = AdapterTestPort(adapter: adapter)
        return await withinHangBound { await port.waitForLanes { Self.count($0) >= count } }
    }

    /// Waits until `check` holds for the lanes.
    func waitFor(_ check: @escaping @Sendable (MembershipLanesSnapshot) -> Bool) async -> Bool {
        let port = AdapterTestPort(adapter: adapter)
        return await withinHangBound { await port.waitForLanes(check) }
    }
}
