// Tests/SwiftStateTreeTransportTests/TransportTestHelpers.swift

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// The router's join, without the router: the adapter's in-turn join (#69) with a JoinResponse
/// builder, so the join completes at its flip with its JoinResponse and firstSync (#1333: this
/// was `keeper.join` + `registerSession` + `syncStateForNewPlayer`, the not-in-turn path). The
/// keeper needs the adapter as its transport.
/// Binds `keeper` to `adapter` as a host does: only when its transport isn't this adapter
/// already. A repeat `setTransport` isn't a no-op: it rebinds, which cancels the keeper's
/// writer-drain retries and makes earlier sync tickets stale, and a host never does it.
func bindKeeperOnce<State: StateNodeProtocol>(_ keeper: LandKeeper<State>, to adapter: TransportAdapter) async {
    if let bound = await keeper.transportForTesting, (bound as AnyObject) === adapter { return }
    await keeper.setTransport(adapter)
}

func simulateRouterJoin<State: StateNodeProtocol>(
    adapter: TransportAdapter,
    keeper: LandKeeper<State>,
    sessionID: SessionID,
    clientID: ClientID,
    playerID: PlayerID,
    authInfo: AuthenticatedInfo? = nil,
    waitsByEvent: Bool = false
) async throws {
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
    #expect(joined.completedInTurn, "the join took the not-in-turn path")
    // The adapter's outbound writer sends asynchronously; let firstSync reach the transport.
    // `waitsByEvent` waits for the writer's consumer instead of polling.
    if waitsByEvent {
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    } else {
        #expect(await adapter.waitForOutboundDrain(), "outbound writer did not drain")
    }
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

    /// Polls until a cycle is held (no fixed sleeps as synchronization).
    func waitUntilHeld(timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !isHeld {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out waiting for a sync cycle to be held")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// The not-in-turn join (the keeper's `join`, then `registerSession`), for the rows whose premise
/// exists only on that path: a keeper with members never bound to a transport, or a scenario
/// written on this path (the deferred-leave row splits a join open on it; its keeper is bound).
/// They go with the path's removal (#1333 PR C). Every other row uses `simulateRouterJoin`.
func simulateRouterJoinNotInTurn<State: StateNodeProtocol>(
    adapter: TransportAdapter,
    keeper: LandKeeper<State>,
    sessionID: SessionID,
    clientID: ClientID,
    playerID: PlayerID,
    authInfo: AuthenticatedInfo? = nil
) async throws {
    let playerSession = PlayerSession(
        playerID: playerID.rawValue,
        deviceID: "dev-mock-\(playerID.rawValue)",
        metadata: authInfo?.metadata ?? [:],
        // As the adapter does (#1097 step 6): verified only with authentication. A test that
        // takes over by name without it opts its land in.
        isVerified: authInfo != nil
    )
    
    // 1. Join Keeper (executes OnJoin rules)
    // We explicitly call keeper.join here because TransportAdapter expects the keeper to be aware of the player
    // AND TransportAdapter.registerSession expects to be called AFTER a successful join.
    // On a tick land the join completes at the next tick (#954 5c): step ticks at settled
    // points until it is answered.
    let decision = try await joinSteppingTicksOnTickLand(keeper) {
        try await keeper.join(session: playerSession, clientID: clientID, sessionID: sessionID, services: LandServices())
    }
    
    // The join joins as the player it requested (#1309).

    let finalPlayerID = PlayerID(playerSession.playerID)

    guard decision == .allow else {
        throw NSError(domain: "TestError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Join denied"])
    }
    
    // 2. Register with Adapter
    await adapter.registerSession(
        sessionID: sessionID,
        clientID: clientID,
        playerID: finalPlayerID,
        authInfo: authInfo
    )
    
    // 3. Allocate playerSlot (simulates what performJoin does)
    _ = await adapter.allocatePlayerSlot(accountKey: finalPlayerID.rawValue, for: finalPlayerID)
    
    // 4. Send initial state snapshot
    // In production this happens AFTER JoinResponse is sent to ensure correct message order.
    // In tests we call it directly since we don't have the actual WebSocket message flow.
    await adapter.syncStateForNewPlayer(playerID: finalPlayerID, sessionID: sessionID)
    // The adapter's outbound writer sends asynchronously; let firstSync reach the transport.
    #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
}
