// Tests/SwiftStateTreeTestSupport/AdapterTestHarness.swift
//
// The keeper's test harness with a transport adapter attached (#1319 §3.2): the form for a test
// that builds a `TransportAdapter` over its keeper. It builds the keeper through
// `KeeperTestHarness` (loops off, initialization awaited, resolver deadlines off), then the
// adapter over the test's transport, then attaches it (`keeper.setTransport(adapter)`), in that
// order. A join goes through the adapter (`onConnect`, then `performJoin` with a JoinResponse
// builder: the router's in-turn join, admitted in the keeper's step with its JoinResponse and
// firstSync at the flip) and is stepped as the harness steps its own: settle, check, step, until
// the join's call ended. The builder-less, not-in-turn join is retired (#1333): a test of that path
// itself keeps a raw call marked `// keeper-entry: allow #1333`.

import Foundation
import Logging
import SwiftStateTree
import SwiftStateTreeTesting
@testable import SwiftStateTreeTransport
import SwiftStateTurnsTesting

package final class AdapterTestHarness<State: StateNodeProtocol>: Sendable {
    /// The keeper's harness: ticks, state reads, resolver holds, leave, finish.
    package let land: KeeperTestHarness<State>
    package let adapter: TransportAdapter
    package let transport: any Transport
    /// The land's ID, as the JoinResponse names it.
    package let landID: String

    package var keeper: LandKeeper<State> { land.keeper }

    /// A transport config with both environment flags pinned (sync tables, typed leaf values),
    /// so no environment variable reaches a harness's adapter
    /// (`scripts/check-variant-test-selection.sh`). A test that tests one of them passes its own.
    package static func pinnedEnvConfig(useSyncTables: Bool = true, typedLeafValues: Bool = true) -> TransportEnvConfig {
        var config = TransportEnvConfig(
            enableDirtyTracking: true,
            useSnapshotForSync: false,
            syncStrategy: .delta,
            profilingConfig: nil
        )
        config.useSyncTables = useSyncTables
        config.typedLeafValues = typedLeafValues
        return config
    }

    /// The config a bare `TransportAdapter(...)` gets (`fromEnvironment`'s defaults: snapshot sync
    /// on), with the two environment flags pinned: for a migrated row that kept its adapter's
    /// default config (#1333).
    package static func bareAdapterEnvConfig() -> TransportEnvConfig {
        let pinned = pinnedEnvConfig()
        var config = TransportEnvConfig(enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta, profilingConfig: nil)
        config.useSyncTables = pinned.useSyncTables
        config.typedLeafValues = pinned.typedLeafValues
        return config
    }

    /// Builds the keeper's harness, the adapter over `transport` (a `WebSocketTransport` when
    /// nil, with `transportEnvConfig` and `adapterOptions`), and attaches it. The harness always
    /// builds the adapter itself, over its own keeper, transport, land ID and config, so no
    /// environment variable reaches it (`scripts/check-variant-test-selection.sh`); a test sets
    /// only the extras (`AdapterTestOptions`). `configure` runs on the adapter before the
    /// attachment, for the settings a test sets there (a freeze deadline, say, or a flip
    /// timeout: the harness turns the join budget off before it, #1319 §3.2).
    package init(
        _ definition: LandDefinition<State>,
        initialState: State,
        transport: (any Transport)? = nil,
        landID: String? = nil,
        services: LandServices = LandServices(),
        recording: Bool = false,
        logger: Logger? = nil,
        transportEnvConfig: TransportEnvConfig = AdapterTestHarness.pinnedEnvConfig(),
        hangBound: Duration = TurnDriver.hangBound,
        adapterOptions: AdapterTestOptions = AdapterTestOptions(),
        configure: @Sendable (TransportAdapter) async -> Void = { _ in }
    ) async throws {
        let landID = landID ?? "\(definition.id):\(UUID().uuidString)"
        let land = try await KeeperTestHarness(
            definition, initialState: initialState, services: services, landID: landID,
            recording: recording, hangBound: hangBound)
        let transport = transport ?? WebSocketTransport()
        let options = adapterOptions
        let adapter = TransportAdapter(
            keeper: land.keeper, transport: transport, landID: landID,
            transportEnvConfig: transportEnvConfig,
            stateUpdateEncoder: options.stateUpdateEncoder ?? JSONStateUpdateEncoder(),
            encodingConfig: options.encodingConfig, pathHashes: options.pathHashes,
            suppressMissingPathHashesWarning: options.suppressMissingPathHashesWarning,
            logger: logger, joinsThroughRouter: options.joinsThroughRouter, clock: options.clock)
        await Self.setDelegate(adapter, on: transport)
        // The join budget off (#1319 §3.2, #1543): no flip timeout, whatever `JOIN_TIMEOUT_MS`
        // or the test-scoped override says, so a loaded runner never fails a join on the
        // wall-clock budget. A row about the budget sets its own limits in `configure`, which
        // runs after this.
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        await configure(adapter)
        await land.keeper.setTransport(adapter)
        self.land = land
        self.adapter = adapter
        self.transport = transport
        self.landID = landID
    }

    /// The transport's delegate, set on the transport's own executor.
    private static func setDelegate(_ adapter: TransportAdapter, on transport: isolated (any Transport)) {
        transport.delegate = adapter
    }

    /// Connects `session` and submits its join through the adapter, without waiting for the
    /// reply. `client` names the connection's client; `session` by default. A test that connected
    /// the session itself (to read the adapter between the connect and the join) passes
    /// `connect: false`.
    package func begin(join player: String, session: String, client: String? = nil, connect: Bool = true, verified: Bool = false) -> HarnessCall<TransportAdapter.JoinResult?> {
        let adapter = adapter
        let landID = LandID(landID)
        let clientID = ClientID(client ?? session)
        return land.begin(joinAs: player, client: session) { session in
            let client = session
            if connect { await adapter.onConnect(sessionID: SessionID(session), clientID: clientID) }
            // The router's JoinResponse (LandRouter's in-turn join), built by the adapter from
            // the final player ID and slot and sent at the flip, before firstSync.
            let encoding = await adapter.getMessageEncoding()
            let features = adapter.stateUpdateFeatures
            let joinResponse: @Sendable (PlayerID, Int32) throws -> Data = { playerID, playerSlot in
                try TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.joinResponse(
                    requestID: "harness-\(client)", success: true, landType: landID.landType,
                    landInstanceId: landID.instanceId, landID: landID.rawValue, playerID: playerID.rawValue,
                    playerSlot: playerSlot, encoding: encoding, reason: nil,
                    stateUpdateFeatures: features.isEmpty ? nil : features))
            }
            return try await adapter.performJoin( // keeper-entry: allow the harness's own join
                playerSession: PlayerSession(playerID: player, isVerified: verified),
                clientID: clientID, sessionID: SessionID(session), authInfo: nil, joinResponse: joinResponse)
        }
    }

    /// The join's reply: settle, check, step, until its call ended.
    package func reply(of call: HarnessCall<TransportAdapter.JoinResult?>, within bound: StepBound = .ticks(8)) async throws -> TransportAdapter.JoinResult? {
        try await land.reply(of: call, within: bound)
    }

    /// `begin`, then the reply.
    @discardableResult
    package func join(_ player: String, session: String, client: String? = nil, connect: Bool = true, verified: Bool = false, within bound: StepBound = .ticks(8)) async throws -> TransportAdapter.JoinResult? {
        try await reply(of: begin(join: player, session: session, client: client, connect: connect, verified: verified), within: bound)
    }
}

/// The adapter settings a test may set on `AdapterTestHarness`'s adapter (#1333, Review on
/// #1374): the harness builds the adapter, and these are the only parts left open. The
/// defaults are `TransportAdapter.init(keeper:…)`'s.
package struct AdapterTestOptions: Sendable {
    package var encodingConfig: TransportEncodingConfig?
    package var pathHashes: [String: UInt32]?
    package var suppressMissingPathHashesWarning: Bool
    package var stateUpdateEncoder: (any StateUpdateEncoder)?
    package var joinsThroughRouter: Bool
    package var clock: any TurnClock

    package init(
        encodingConfig: TransportEncodingConfig? = nil,
        pathHashes: [String: UInt32]? = nil,
        suppressMissingPathHashesWarning: Bool = false,
        stateUpdateEncoder: (any StateUpdateEncoder)? = nil,
        joinsThroughRouter: Bool = false,
        clock: any TurnClock = SystemTurnClock()
    ) {
        self.encodingConfig = encodingConfig
        self.pathHashes = pathHashes
        self.suppressMissingPathHashesWarning = suppressMissingPathHashesWarning
        self.stateUpdateEncoder = stateUpdateEncoder
        self.joinsThroughRouter = joinsThroughRouter
        self.clock = clock
    }
}
