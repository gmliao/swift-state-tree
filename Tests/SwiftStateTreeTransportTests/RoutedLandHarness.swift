// Tests/SwiftStateTreeTransportTests/RoutedLandHarness.swift
//
// The routed form of the test entry point (#1319 §3.2.1): a transport, the land type registry,
// a land manager and a router, built in that order, with the router as the transport's
// delegate. The router makes a land inside its first join, so a test can't reach that land's
// adapter before the join; the form owns the join instead.
//
// The join budget is off by default (#1543): the router's own budget is `.zero`, and every join
// frame the form sends goes inside `JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero)`,
// which reaches the adapter the router makes (the adapter's flip wait falls back to it when the
// router hands it no deadline; #1319 plan P4). `joinBudget:` turns that off for a row about the
// budget: the router gets that budget and the frame goes without the task-local.
//
// A join frame sent past the form would skip the task-local, so the form keeps its router and
// transport to itself (Review-2's n1 on #1548): joins go through `begin(join:)`, other frames
// through `send(_:from:)`, which refuses a join.
//
// It lives in the Transport test target, not in `SwiftStateTreeTestSupport` as the plan placed it:
// a land manager and a router build adapters from the environment, and only the Transport and NIO
// targets run in the sync-tables-off variant (`scripts/check-variant-test-selection.sh`, R3).

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

final class RoutedLandHarness<State: StateNodeProtocol>: Sendable {
    /// The manager, for rows about a land's creation, recreation and drain.
    let manager: LandManager<State>
    private let transport: WebSocketTransport
    private let router: LandRouter<State>
    private let landType: String
    /// The router's budget when a row asked for one; nil: the budget is off.
    private let joinBudget: Duration?
    private let definition: @Sendable (LandID) -> LandDefinition<State>
    private let initialState: @Sendable (LandID) -> State

    /// Builds the stack for one land type. `definition` and `initialState` make each land the
    /// router or the manager creates. `joinBudget`: nil (the default) turns the join budget off;
    /// a value is the router's budget for a row about it.
    init(
        landType: String,
        definition: @escaping @Sendable (LandID) -> LandDefinition<State>,
        initialState: @escaping @Sendable (LandID) -> State,
        allowAutoCreateOnJoin: Bool = true,
        joinBudget: Duration? = nil
    ) async throws {
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, landID in definition(landID) },
            initialStateFactory: { _, landID in initialState(landID) }
        )
        let manager = LandManager<State>(
            landFactory: { landID in definition(landID) },
            initialStateFactory: { landID in initialState(landID) },
            transport: transport
        )
        let router = LandRouter<State>(
            landManager: manager, landTypeRegistry: registry, transport: transport,
            allowAutoCreateOnJoin: allowAutoCreateOnJoin
        )
        await transport.setDelegate(router)
        await router.setJoinTimeoutForTesting(joinBudget ?? .zero)
        self.manager = manager
        self.transport = transport
        self.router = router
        self.landType = landType
        self.joinBudget = joinBudget
        self.definition = definition
        self.initialState = initialState
    }

    /// Creates the land `instance`, as the router would, so a row knows its keeper before the
    /// join (a tick land's join is stepped through it).
    func land(instance: String) async throws -> LandContainer<State> {
        let landID = LandID(landType: landType, instanceId: instance)
        return try await manager.getOrCreateLand(
            landID: landID, definition: definition(landID), initialState: initialState(landID), metadata: [:])
    }

    /// Connects `session`, its client named `client` (`session` by default).
    func connect(_ session: String, client: String? = nil) async {
        await router.onConnect(sessionID: SessionID(session), clientID: ClientID(client ?? session))
    }

    /// Connects a recording client so a test can inspect the actual handshake frames.
    func connect(_ session: String, connection: any WebSocketConnection) async {
        await transport.handleConnection(sessionID: SessionID(session), connection: connection, authInfo: nil)
    }

    func refusedHandshakeFramesForTesting(_ sessionID: SessionID) async -> Int {
        await router.refusedHandshakeFramesForTesting(sessionID)
    }

    /// Holds router steps without exposing the router or bypassing the join budget override.
    func installRouterHolds(_ hook: @escaping @Sendable (LandRouterHoldPoint) async -> Void) async {
        await router.installHolds(hook)
    }

    /// Sends `player`'s join from `session` (connected first unless `connect` is false), to
    /// `instance`, or to a new land when nil, without waiting. The task ends when the router's
    /// handler returns; the frame goes under the budget override unless the row set a budget.
    func begin(
        join player: String, session: String, instance: String? = nil, requestID: String? = nil,
        connect: Bool = true, metadata: [String: AnyCodable]? = StateUpdateFeature.joinMetadata
    ) async throws -> Task<Void, Never> {
        if connect { await self.connect(session) }
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: requestID ?? "join-\(session)", landType: landType, landInstanceId: instance,
            playerID: player, deviceID: nil, metadata: metadata))
        let router = self.router
        let budgetOff = joinBudget == nil
        let id = SessionID(session)
        return Task {
            if budgetOff {
                await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero) { await router.onMessage(frame, from: id) }
            } else {
                await router.onMessage(frame, from: id)
            }
        }
    }

    /// Waits for `call`'s handler to return and for the join's flip wait to end; on a tick land
    /// made with `land(instance:)` it steps that land's ticks until the keeper answers. Returns
    /// the land the session was bound to, or nil when the join was refused. Bounded: a join that
    /// never ends throws `ManualTickError.notAnswered`.
    func reply(of call: Task<Void, Never>, session: String, keeper: LandKeeper<State>? = nil) async throws -> LandID? {
        if let keeper {
            try await joinSteppingTicksOnTickLand(keeper) { await call.value }
        } else if !(await withinHangBound({ await call.value })) {
            throw ManualTickError.notAnswered(afterTicks: 0)
        }
        let router = self.router
        if !(await withinHangBound({ await router.waitForNoPendingFlipForTesting() })) {
            throw ManualTickError.notAnswered(afterTicks: 0)
        }
        return await router.getBoundLandID(for: SessionID(session))
    }

    /// `begin`, then the reply.
    @discardableResult
    func join(_ player: String, session: String, instance: String? = nil) async throws -> LandID? {
        let keeper: LandKeeper<State>? = if let instance { try await land(instance: instance).keeper } else { nil }
        return try await reply(of: begin(join: player, session: session, instance: instance), session: session, keeper: keeper)
    }

    /// Sends a frame that isn't a join from `session`. A join frame is refused: it would go past
    /// the budget override (`begin(join:)` sends joins).
    func send(_ frame: Data, from session: String) async throws {
        if let message = try? JSONDecoder().decode(TransportMessage.self, from: frame), message.kind == .join {
            throw RoutedLandHarnessError.joinFrameOutsideBegin
        }
        await router.onMessage(frame, from: SessionID(session))
    }

    /// The transport's disconnect of `session`, and its forward to the land.
    func disconnect(_ session: String) async {
        await transport.handleDisconnection(sessionID: SessionID(session))
        await router.waitForDisconnectForwardsForTesting()
    }

    /// Every JoinResponse built from now on throws `error`.
    func failJoinResponses(_ error: any Error) async {
        await router.installJoinResponseEncoderForTesting { _ in throw error }
    }

    /// The router's sessions step of a shutdown: every session's leave, then its close.
    func closeSessionsForShutdown(progress: ShutdownLeaveProgress) async {
        await router.closeSessionsForShutdown(progress: progress)
    }

    /// The router's sessions step of a land's stop, each closed with `close`.
    func closeSessions(boundTo epoch: Epoch, with close: SessionClose) async {
        await router.closeSessions(boundTo: epoch) { close }
    }

    /// The land the router bound `session` to.
    func boundLandID(for session: String) async -> LandID? {
        await router.getBoundLandID(for: SessionID(session))
    }

    /// The container of the land the router bound `session` to.
    func container(for session: String) async -> LandContainer<State>? {
        guard let landID = await boundLandID(for: session) else { return nil }
        return await manager.getLand(landID: landID)
    }

    /// The router's budget on joins it starts now: nil when the budget is off (#1543's control).
    var routerJoinBudget: Duration? {
        get async { await router.joinBudget }
    }
}

enum RoutedLandHarnessError: Error, Equatable {
    /// A join frame was handed to `send(_:from:)`.
    case joinFrameOutsideBegin
}
