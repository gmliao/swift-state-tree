// #1775: a hosted land whose JoinResponse can't be encoded fails, and the client whose join it was is
// closed with 4016, whichever comes first: the router's answer or the host's stop. In both of a
// join's channels.

import Foundation
import Logging
@testable import SwiftStateTree
@testable import SwiftStateTreeNIO
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import Testing

@StateNodeBuilder
private struct FailedJoinState: StateNodeProtocol {
    @Sync(.broadcast) var players: [String] = []
}

private struct EncodeFailed: Error {}

@Suite("#1775: a join whose response can't be encoded is closed with 4016", .serialized, .timeLimit(.minutes(4)))
struct FailedJoinResponseCloseTests {
    /// Which comes first after the land failed.
    enum First: CaseIterable, Sendable {
        /// The router answers the join and unbinds the session; the stop then doesn't list it.
        case router
        /// The stop lists the session; the router's handler finds its attempt gone.
        case stop
    }

    private static let landType = "failed-join"

    private static func joinFrame(_ player: String) throws -> Data {
        try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-\(player)", landType: landType, landInstanceId: "one", playerID: player, deviceID: nil,
            metadata: StateUpdateFeature.joinMetadata))
    }

    /// Mutant: the router's answer closes nothing; the client whose join failed first hears nothing
    /// and stays connected.
    @Test("one close, 4016, and no frame, in either order, by calls and by mail", arguments: First.allCases, [MembershipChannel.calls, .mail])
    func closedOnce(first: First, channel: MembershipChannel) async throws {
        let land = Land(Self.landType, using: FailedJoinState.self) {
            Rules { OnJoin { (state: inout FailedJoinState, ctx: LandContext) in state.players.append(ctx.playerID.rawValue) } }
        }
        let logger = Logger(label: "failed-join")
        let host = NIOLandHost(configuration: NIOLandHostConfiguration(host: "127.0.0.1", port: 0, logger: logger, eventLoopThreads: 1))
        try await MembershipChannel.$testDefault.withValue(channel) {
            try await host.register(
                landType: Self.landType, land: land, initialState: FailedJoinState(), webSocketPath: "/game/\(Self.landType)",
                configuration: NIOLandServerConfiguration(logger: logger, allowAutoCreateOnJoin: true, transportEncoding: .json))
        }
        try await host.start()
        let server = try #require(await host.shutdownParticipantsForTesting.first as? NIOLandServer<FailedJoinState>)
        let router = server.landRouter, transport = server.transport
        let landID = LandID(landType: Self.landType, instanceId: "one")
        let failing = SessionID("s1"), other = SessionID("s2")

        // A second player, properly joined.
        let otherConnection = ClientEventLog()
        await transport.handleConnection(sessionID: other, connection: otherConnection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: other, data: try Self.joinFrame("p2"))
        try #require(await pollUntil { await router.isJoinedPhaseForTesting(other) }) // wall-clock: the router's phase has no event to wait on
        let container = try #require(await server.landManager.getLand(landID: landID))
        #expect(container.transportAdapter.membershipChannel == channel)

        await router.installJoinResponseEncoderForTesting { _ in throw EncodeFailed() }
        // The stop before it lists the sessions; the join's handler with its answer in hand; the list.
        let stop = TestGate(), handler = TestGate(), listed = TestGate()
        defer { stop.open(); handler.open() }
        listed.open()
        if first == .stop { stop.open() } else { handler.open() }
        await server.landManager.installHolds(HoldRegistry<LandManagerHoldPoint>().on(.stopDetached) { await stop.arrive() }.hook)
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await handler.arrive() }.on(.stopSnapshot) { await listed.arrive() }.hook)

        let connection = ClientEventLog()
        await transport.handleConnection(sessionID: failing, connection: connection, authInfo: nil)
        let frame = try Self.joinFrame("p1")
        let join = Task { await transport.handleIncomingMessage(sessionID: failing, data: frame) }
        switch first {
        case .router:
            try #require(await stop.waitForArrivals(1), "the failure's stop never began")
            try #require(await withinHangBound { await join.value }, "the router never answered")
            let bound = await router.isBound(sessionID: failing)
            try #require(!bound && listed.arrivalCount == 0, "control: the stop has listed the sessions")
            stop.open()
        case .stop:
            try #require(await handler.waitForArrivals(1), "the join never had its answer")
            try #require(await listed.waitForArrivals(1), "the stop never listed the sessions")
            handler.open()
            try #require(await withinHangBound { await join.value }, "the router never returned")
        }

        try #require(await withinHangBound { await container.keeper.forceShutdown() })
        try #require(await withinHangBound { _ = await server.stopLand(landID: landID) })
        await transport.flushSessionQueues()
        #expect(container.keeper.failure?.kind == .responseEncode)
        // Read first: an #expect with the await inside doesn't print the list.
        let received = await connection.events, otherReceived = await otherConnection.events
        #expect(received == ["close 4016"])
        #expect(await transport.connectionGeneration(for: failing) == nil, "the connection is still listed")
        #expect(await container.transportAdapter.joinHostTablesForTesting() == "")
        #expect(otherReceived.filter { $0.hasPrefix("close") } == ["close 4016"], "\(otherReceived)")
        #expect(otherReceived.allSatisfy { !$0.contains("retry") }, "\(otherReceived)")
        try await host.shutdown()
        let afterShutdown = await connection.events
        #expect(afterShutdown == ["close 4016"], "closed a second time")
    }
}
