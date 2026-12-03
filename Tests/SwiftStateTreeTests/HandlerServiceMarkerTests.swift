// Tests/SwiftStateTreeTests/HandlerServiceMarkerTests.swift
//
// A handler's services are pure services and sinks (#855): a live keeper's handlers reach both,
// and a replaying keeper drops the sinks, from the land's services and from a player's join
// services alike, so a sink's call isn't repeated on replay. On a reevaluation keeper a join
// adds an observer without OnJoin (LandKeeper's join path); the replayed handlers for its
// player ID merge its services. A service with both markers stays
// on replay, so validate reads the same answer live and replayed.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree

/// A pure service: a value handlers read.
struct MarkerPrice: PureLandService {
    let value: Int
}

/// A sink: counts the calls it gets.
final class MarkerStats: LandSinkService, @unchecked Sendable {
    private let count = Mutex(0)
    func note() { count.withLock { $0 += 1 } }
    var calls: Int { count.withLock { $0 } }
}

/// A service with both markers. A handler can't fetch it; validate reads it as pure.
struct MarkerBoth: PureLandService, LandSinkService {
    let value: Int
}

@StateNodeBuilder
struct MarkerState: StateNodeProtocol {
    @Sync(.broadcast) var priceAtJoin: Int = 0
    @Sync(.broadcast) var bothInValidate: Int = 0
    @Sync(.broadcast) var ticks: Int = 0
}

@Payload
struct MarkerBuy: ActionPayload {
    typealias Response = MarkerBought
}

@Payload
struct MarkerBought: ResponsePayload {
    let paid: Int
}

private let markerLandID = "handler-service-markers:local"

private func markerLand() -> LandDefinition<MarkerState> {
    Land("handler-service-markers", using: MarkerState.self) {
        Rules {
            // An observer's join on a replaying keeper runs CanJoin with its join services as
            // the context's override: the merge's other half.
            CanJoin { _, session, ctx in
                ctx.services.get(MarkerStats.self)?.note()
                return .allow(playerID: PlayerID(session.playerID))
            }
            OnJoin { state, ctx in
                state.priceAtJoin = ctx.services.get(MarkerPrice.self)?.value ?? -1
                ctx.services.get(MarkerStats.self)?.note()
            }
            HandleAction(MarkerBuy.self, validate: { (_: MarkerState, _: MarkerBuy, ctx: ValidateContext) in
                ctx.services.get(MarkerBoth.self)?.value ?? -1
            }, apply: { (state: inout MarkerState, _: MarkerBuy, paid: Int, ctx: LandContext) in
                state.bothInValidate = paid
                ctx.services.get(MarkerStats.self)?.note()
                return MarkerBought(paid: paid)
            })
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.services.get(MarkerStats.self)?.note()
            }
        }
    }
}

private func markerServices(_ stats: MarkerStats) -> LandServices {
    var services = LandServices()
    services.register(MarkerPrice(value: 3), as: MarkerPrice.self)
    services.register(stats, as: MarkerStats.self)
    services.register(MarkerBoth(value: 5), as: MarkerBoth.self)
    return services
}

private let markerPlayer = PlayerID("p"), markerClient = ClientID("c"), markerSession = SessionID("s")

private func tempRecordPath() -> String {
    FileManager.default.temporaryDirectory.appendingPathComponent("handler-service-markers-\(UUID().uuidString).sstr").path
}

/// The live run, recorded: a join, an action and two ticks. Returns the record and the state.
private func recordLive(stats: MarkerStats) async throws -> (path: String, state: MarkerState) {
    let keeper = LandKeeper<MarkerState>(
        definition: markerLand(), initialState: MarkerState(), services: markerServices(stats),
        enableLiveStateHashRecording: true, autoStartLoops: false, landID: markerLandID
    )
    let recorder = try #require(await keeper.getReevaluationRecorder())
    await keeper.awaitInitialization()
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: markerLandID, landType: "handler-service-markers",
        createdAt: Date(timeIntervalSince1970: 1_800_000_000), metadata: [:],
        landDefinitionID: "handler-service-markers", rngSeed: await keeper.getRngSeed()
    ))
    try await keeper.join(playerID: markerPlayer, clientID: markerClient, sessionID: markerSession)
    _ = try await keeper.handleActionEnvelope(
        ActionEnvelope(typeIdentifier: String(describing: MarkerBuy.self), payload: AnyCodable(MarkerBuy())),
        playerID: markerPlayer, clientID: markerClient, sessionID: markerSession
    )
    await keeper.stepTickOnce()
    await keeper.stepTickOnce()
    await keeper.waitForRecorderSubmissionsForTesting()
    let path = tempRecordPath()
    try await recorder.save(to: path)
    return (path, await keeper.currentState())
}

@Suite("A handler's services are pure services and sinks; replay drops the sinks (#855)")
struct HandlerServiceMarkerTests {
    @Test("Live, handlers reach the pure service and the sink; validate reads the both-markers service")
    func liveReachesBoth() async throws {
        let stats = MarkerStats()
        let (path, live) = try await recordLive(stats: stats)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(live.priceAtJoin == 3)
        #expect(live.bothInValidate == 5)
        #expect(live.ticks == 2)
        // CanJoin, OnJoin, the action and two ticks.
        #expect(stats.calls == 5)
    }

    @Test("Replayed, the sink is never called, and the pure and both-markers reads match the live run")
    func replayDropsTheSink() async throws {
        let liveStats = MarkerStats()
        let (path, live) = try await recordLive(stats: liveStats)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let replayStats = MarkerStats()
        let replay = LandKeeper<MarkerState>(
            definition: markerLand(), initialState: MarkerState(), mode: .reevaluation,
            reevaluationSource: try ReevaluationRecordFile.openSource(filePath: path),
            services: markerServices(replayStats), autoStartLoops: false
        )
        await replay.stepTickOnce()
        await replay.stepTickOnce()
        let replayed = await replay.currentState()

        #expect(replayed.priceAtJoin == live.priceAtJoin)
        #expect(replayed.bothInValidate == live.bothInValidate, "a both-markers service stays on replay")
        #expect(replayed.ticks == live.ticks)
        #expect(replayStats.calls == 0, "a replaying keeper registers no sink")
    }

    @Test("On a replaying keeper, a sink in an observer's join services is dropped where the context merges them")
    func replayDropsAnObserversSink() async throws {
        let (path, _) = try await recordLive(stats: MarkerStats())
        defer { try? FileManager.default.removeItem(atPath: path) }

        // The land's own services hold no sink, so only the merge-time filter can drop this one.
        var landServices = LandServices()
        landServices.register(MarkerPrice(value: 3), as: MarkerPrice.self)
        landServices.register(MarkerBoth(value: 5), as: MarkerBoth.self)
        let replay = LandKeeper<MarkerState>(
            definition: markerLand(), initialState: MarkerState(), mode: .reevaluation,
            reevaluationSource: try ReevaluationRecordFile.openSource(filePath: path),
            services: landServices, autoStartLoops: false
        )
        await replay.awaitInitialization()
        // An observer under the recorded player's ID: a reevaluation keeper runs its CanJoin with
        // the join services as the override, adds it to the players without OnJoin, and the
        // replayed handlers for that ID merge its services.
        let observerStats = MarkerStats()
        var joinServices = LandServices()
        joinServices.register(observerStats, as: MarkerStats.self)
        try await replay.join(playerID: markerPlayer, clientID: markerClient, sessionID: markerSession, services: joinServices)
        await replay.stepTickOnce()
        await replay.stepTickOnce()

        #expect(await replay.currentState().bothInValidate == 5, "the recorded action replayed")
        #expect(observerStats.calls == 0, "a replaying keeper drops a sink from a player's services")
    }
}
