// Tests/SwiftStateTreeTests/HandlerServiceMarkerTests.swift
//
// A handler's services are pure services and sinks (#855): a live keeper's handlers reach both,
// and a replaying keeper drops the sinks, from the land's services and from a player's join
// services alike, so a sink's call isn't repeated on replay. On a reevaluation keeper a join
// adds an observer without OnJoin (LandKeeper's join path); the replayed handlers for its
// player ID merge its services. A service with both markers stays
// on replay, so validate reads the same answer live and replayed.

import Foundation
import Logging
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

/// A sink base class. Its pure subclass, registered under it, is a sink to handlers (#1018).
class MarkerBaseSink: LandSinkService, @unchecked Sendable {
    private let count = Mutex(0)
    func note() { count.withLock { $0 += 1 } }
    var calls: Int { count.withLock { $0 } }
}

/// A pure subclass of a sink class.
final class MarkerPureSub: MarkerBaseSink, PureLandService, @unchecked Sendable {}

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
                ctx.services.get(MarkerBaseSink.self)?.note()
            }
        }
    }
}

/// The land's services; `baseSink`, when given, is registered under `MarkerBaseSink`.
private func markerServices(_ stats: MarkerStats, baseSink: MarkerBaseSink? = nil) -> LandServices {
    var services = LandServices()
    if let baseSink { services.register(baseSink, as: MarkerBaseSink.self) }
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
private func recordLive(
    stats: MarkerStats, baseSink: MarkerBaseSink? = nil
) async throws -> (path: String, state: MarkerState) {
    let keeper = LandKeeper<MarkerState>(
        definition: markerLand(), initialState: MarkerState(), services: markerServices(stats, baseSink: baseSink),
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

@Suite("A replaying keeper decides a sink by the type it was registered under too (#1018)")
struct SinkRegisteredTypeTests {
    @Test("A pure subclass registered under a sink base class is dropped")
    func pureSubclassUnderSinkBaseIsDropped() {
        var services = LandServices()
        services.register(MarkerPureSub(), as: MarkerBaseSink.self)
        #expect(services.get(MarkerBaseSink.self) != nil)
        #expect(services.removingSinks().get(MarkerBaseSink.self) == nil)
    }

    @Test("A sink registered under the existential is still dropped, by its value")
    func existentialSinkIsDropped() {
        var services = LandServices()
        services.register(MarkerStats() as any LandSinkService, as: (any LandSinkService).self)
        #expect(services.get((any LandSinkService).self) != nil)
        #expect(services.removingSinks().get((any LandSinkService).self) == nil)
    }

    @Test("A both-markers type and a pure subclass registered under itself stay")
    func pureRegistrationsStay() {
        var services = LandServices()
        services.register(MarkerBoth(value: 5), as: MarkerBoth.self)
        services.register(MarkerPureSub(), as: MarkerPureSub.self)
        let replayed = services.removingSinks()
        #expect(replayed.get(MarkerBoth.self)?.value == 5)
        #expect(replayed.get(MarkerPureSub.self) != nil)
    }

    @Test("A merge keeps each registration's registered type: a sink key goes, a pure key stays")
    func mergeKeepsEachRegisteredType() {
        var base = LandServices()
        base.register(MarkerPureSub(), as: MarkerPureSub.self)
        var player = LandServices()
        player.register(MarkerPureSub(), as: MarkerBaseSink.self)
        let merged = base.merging(player).removingSinks()
        #expect(merged.get(MarkerBaseSink.self) == nil)
        #expect(merged.get(MarkerPureSub.self) != nil)
    }

    @Test("On one key, the merge's winner decides, in either order")
    func mergeOnOneKeyKeepsTheWinner() {
        // One key has one registered type, so the flag is the same on both sides; the stored
        // values differ: a sink-only value and a both-markers one.
        var sink = LandServices()
        sink.register(MarkerStats() as any LandSinkService, as: (any LandSinkService).self)
        var both = LandServices()
        both.register(MarkerBoth(value: 5) as any LandSinkService, as: (any LandSinkService).self)

        let sinkWins = both.merging(sink).removingSinks()
        #expect(sinkWins.get((any LandSinkService).self) == nil)
        let bothWins = sink.merging(both).removingSinks()
        #expect((bothWins.get((any LandSinkService).self) as? MarkerBoth)?.value == 5)
    }

    @Test("Replayed, a pure subclass registered under a sink base class is never called")
    func replayNeverCallsIt() async throws {
        let liveSink = MarkerPureSub()
        let (path, live) = try await recordLive(stats: MarkerStats(), baseSink: liveSink)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(liveSink.calls == 2, "live, both ticks call it")

        let replaySink = MarkerPureSub()
        let replay = LandKeeper<MarkerState>(
            definition: markerLand(), initialState: MarkerState(), mode: .reevaluation,
            reevaluationSource: try ReevaluationRecordFile.openSource(filePath: path),
            services: markerServices(MarkerStats(), baseSink: replaySink), autoStartLoops: false
        )
        await replay.stepTickOnce()
        await replay.stepTickOnce()

        #expect(await replay.currentState().ticks == live.ticks)
        #expect(replaySink.calls == 0, "a replaying keeper drops a service whose registered type is a sink")
    }
}

/// A service with no marker: a handler's context can't fetch it.
private struct MarkerUnmarkedClock: Sendable {
    let now: Int
}

@Suite("A ResolverContext built by hand sees only the services it is given (#1019)")
struct ResolverContextServicesTests {
    private func landContext() -> LandContext {
        var services = LandServices()
        services.register(MarkerUnmarkedClock(now: 7), as: MarkerUnmarkedClock.self)
        return LandContext(
            landID: markerLandID, playerID: markerPlayer, clientID: markerClient, sessionID: markerSession,
            services: services, logger: Logger(label: "test"), deviceID: nil, metadata: [:],
            emitEventHandler: { _, _ in }, requestSyncNowHandler: { }, requestSyncBroadcastOnlyHandler: { }
        )
    }

    @Test("The public init reads the services argument, not the land context's bag")
    func publicInitTakesItsArgument() {
        let ctx = landContext()
        let empty = ResolverContext(landContext: ctx, currentState: MarkerState(), services: LandServices())
        #expect(empty.services.get(MarkerUnmarkedClock.self) == nil)

        var given = LandServices()
        given.register(MarkerUnmarkedClock(now: 9), as: MarkerUnmarkedClock.self)
        let withGiven = ResolverContext(landContext: ctx, currentState: MarkerState(), services: given)
        #expect(withGiven.services.get(MarkerUnmarkedClock.self)?.now == 9)
        #expect(withGiven.playerID == markerPlayer)
    }

    @Test("The runtime's init keeps the land context's full services")
    func runtimeInitKeepsAll() {
        let resolverContext = ResolverContext(landContext: landContext(), currentState: MarkerState())
        #expect(resolverContext.services.get(MarkerUnmarkedClock.self)?.now == 7)
    }
}
