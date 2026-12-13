import Foundation
import Testing
@_spi(Testing) import SwiftStateTree
import SwiftStateTreeDeterministicMath
@testable import GameContent

@Suite("Visibility test land knobs")
struct VisibilityTestLandTests {
    @Test("Settings come from the environment, clamped, with defaults; an unknown filter throws")
    func settingsFromEnvironment() throws {
        #expect(try VisibilityTestSettings.fromEnvironment([:]) == VisibilityTestSettings())
        #expect(VisibilityTestSettings() == VisibilityTestSettings(entityCount: 40, viewRadius: 15, filter: .radius))
        let settings = try VisibilityTestSettings.fromEnvironment([
            VisibilityTestEnvKeys.entityCount: "640",
            VisibilityTestEnvKeys.viewRadius: "8.5",
            VisibilityTestEnvKeys.filter: "all",
        ])
        #expect(settings == VisibilityTestSettings(entityCount: 640, viewRadius: 8.5, filter: .all))
        #expect(try VisibilityTestSettings.fromEnvironment([VisibilityTestEnvKeys.filter: "broadcast"]).filter == .broadcast)
        // Out of range or malformed: refused, never clamped into another cell.
        for bad in [
            [VisibilityTestEnvKeys.entityCount: "0"], [VisibilityTestEnvKeys.entityCount: "5000"],
            [VisibilityTestEnvKeys.entityCount: "forty"], [VisibilityTestEnvKeys.viewRadius: "1000"],
            [VisibilityTestEnvKeys.viewRadius: "0.5"], [VisibilityTestEnvKeys.filter: "none"],
        ] {
            #expect(throws: VisibilityTestSettingsError.self) { _ = try VisibilityTestSettings.fromEnvironment(bad) }
        }
        let edges = try VisibilityTestSettings.fromEnvironment([VisibilityTestEnvKeys.entityCount: "4096", VisibilityTestEnvKeys.viewRadius: "200"])
        #expect(edges.entityCount == 4096 && edges.viewRadius == 200)
    }

    @Test("The first four slots keep their positions; up to 16 viewers get distinct positions")
    func viewerSlots() {
        for slot in 0..<4 {
            #expect(VisibilityTestConfig.viewerPosition(slot: slot) == VisibilityTestConfig.viewerSlots[slot])
        }
        let positions = (0..<VisibilityTestConfig.maxPlayers).map { VisibilityTestConfig.viewerPosition(slot: $0) }
        #expect(Set(positions.map { "\($0.v.x),\($0.v.y)" }).count == VisibilityTestConfig.maxPlayers)
        #expect(VisibilityTestConfig.viewerPosition(slot: 4) == Position2(x: 12.5, y: 12.5))
        #expect(VisibilityTestConfig.viewerPosition(slot: 4 + 16) == VisibilityTestConfig.viewerPosition(slot: 4))
    }

    @Test("Spawn: the first 100 entities start where they always did; 640 entities start apart")
    func spawn() {
        var state = VisibilityTestState()
        VisibilityTest.spawnEntitiesIfNeeded(&state, settings: VisibilityTestSettings(entityCount: 640))
        #expect(state.entities.count == 640)
        // The positions before the offset: (index * 37 % 100, index * 61 % 100).
        for index in [0, 1, 39, 99] {
            #expect(state.entities["e\(index)"]?.position == Position2(x: Float(index * 37 % 100), y: Float(index * 61 % 100)))
        }
        let starts = Set(state.entities.values.map { "\($0.position.v.x),\($0.position.v.y)" })
        #expect(starts.count == 640)
        var most = VisibilityTestState()
        VisibilityTest.spawnEntitiesIfNeeded(&most, settings: VisibilityTestSettings(entityCount: 4096))
        #expect(Set(most.entities.values.map(\.position.v.x)).count == 4096)
        #expect(most.entities.values.allSatisfy { $0.position.v.x <= Position2(x: 100, y: 0).v.x && $0.position.v.y <= Position2(x: 0, y: 100).v.y })

        var defaults = VisibilityTestState()
        VisibilityTest.spawnEntitiesIfNeeded(&defaults, settings: VisibilityTestSettings())
        #expect(defaults.entities.count == 40)
    }

    @Test("Visibility is inclusive at the radius and excludes one quantum past it")
    func radiusBoundary() {
        let settings = VisibilityTestSettings(entityCount: 1, viewRadius: 15)
        let viewer = PlayerID("p0")
        var state = VisibilityTestState()
        VisibilityTest.spawnEntitiesIfNeeded(&state, settings: settings)
        state.viewers[viewer] = Viewer(slot: 0, position: Position2(x: 20, y: 20))

        state.entities["e0"]?.position = Position2(x: 35, y: 20)
        VisibilityTest.updateVisibility(&state, settings: settings)
        #expect(state.entities["e0"]?.visibleTo == [viewer])

        // One quantum (0.001) past the radius.
        state.entities["e0"]?.position = Position2(x: 35.001, y: 20)
        #expect(state.entities["e0"]?.position.v.x == Position2(x: 35, y: 20).v.x + 1)
        VisibilityTest.updateVisibility(&state, settings: settings)
        #expect(state.entities["e0"]?.visibleTo == [])
        #expect(state.viewEntries == 1 && state.viewExits == 1)

        // A smaller radius from the settings applies.
        state.entities["e0"]?.position = Position2(x: 30, y: 20)
        VisibilityTest.updateVisibility(&state, settings: VisibilityTestSettings(entityCount: 1, viewRadius: 8))
        #expect(state.entities["e0"]?.visibleTo == [])
    }

    @Test("Filter radius sends only the entities a player sees; filter all sends every entity")
    func filters() {
        let a = PlayerID("a"), b = PlayerID("b")
        var seen = VisibleEntity()
        seen.id = "e0"
        seen.visibleTo = [a]
        var unseen = VisibleEntity()
        unseen.id = "e1"
        let entities = ["e0": seen, "e1": unseen]
        #expect(Set(VisibilityTest.entities(entities, sentTo: a, filter: .radius).keys) == ["e0"])
        #expect(VisibilityTest.entities(entities, sentTo: b, filter: .radius).isEmpty)
        #expect(Set(VisibilityTest.entities(entities, sentTo: b, filter: .all).keys) == ["e0", "e1"])
    }

    @Test("A record's settings are checked against the replay's; a record without them replays only with the defaults")
    func recordMismatch() {
        let settings = VisibilityTestSettings(entityCount: 160, viewRadius: 8, filter: .all)
        #expect(settings.recordMismatch(settings.recordMetadata) == nil)
        // A record without settings replays only with the defaults.
        #expect(VisibilityTestSettings().recordMismatch([:]) == nil)
        #expect(settings.recordMismatch([:])?.contains("defaults") == true)
        #expect(settings.recordMismatch([VisibilityTestEnvKeys.filter: "all"])?.contains(VisibilityTestEnvKeys.entityCount) == true)
        let other = VisibilityTestSettings(entityCount: 160, viewRadius: 15, filter: .all)
        let mismatch = settings.recordMismatch(other.recordMetadata)
        #expect(mismatch?.contains(VisibilityTestEnvKeys.viewRadius) == true)
        #expect(mismatch?.contains(VisibilityTestEnvKeys.entityCount) == false)
        #expect(VisibilityTestSettings().recordMismatch(VisibilityTestSettings(filter: .all).recordMetadata)?.contains(VisibilityTestEnvKeys.filter) == true)
        // A broadcast twin's record doesn't replay on the per-player state, nor the other way.
        #expect(VisibilityTestSettings(filter: .all).recordMismatch(VisibilityTestSettings(filter: .broadcast).recordMetadata)?.contains(VisibilityTestEnvKeys.filter) == true)
    }

    @Test("The broadcast twin runs the same rules: after the same joins, ticks and actions its state equals the per-player state's")
    func broadcastTwin() async throws {
        func run<State: VisibilityTestStateShape>(_ type: State.Type) async throws -> State {
            let keeper = LandKeeper<State>(
                definition: VisibilityTest.makeLand(State.self, settings: VisibilityTestSettings(entityCount: 40, viewRadius: 15, filter: .broadcast)),
                initialState: State(),
                autoStartLoops: false
            )
            for i in 0..<4 {
                try await keeper.stepTicks(until: { try await keeper.join(playerID: PlayerID("p\(i)"), clientID: ClientID("c\(i)"), sessionID: SessionID(fixed: "s\(i)")) })
            }
            for _ in 0..<60 { await keeper.stepTickOnce() }
            let place = PlaceEntityAction(id: "e3", positions: [Position2(x: 20, y: 20), Position2(x: 50, y: 50)])
            let envelope = ActionEnvelope(typeIdentifier: String(describing: PlaceEntityAction.self), payload: AnyCodable(place))
            _ = try await boundedCall("an action as p0 (\(envelope))") {
                try await keeper.handleActionEnvelope(envelope, playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID(fixed: "s0"))
            }
            for _ in 0..<5 { await keeper.stepTickOnce() }
            try await boundedCall("p3's leave") { try await keeper.leave(playerID: PlayerID("p3"), clientID: ClientID("c3")) }
            await keeper.stepTickOnce()
            return await keeper.currentState()
        }
        let perPlayer = try await run(VisibilityTestState.self)
        let twin = try await run(VisibilityTestBroadcastState.self)
        #expect(perPlayer.viewEntries > 0 && perPlayer.viewExits > 0)
        #expect(twin.entities.count == 40)
        for (id, entity) in perPlayer.entities {
            let other = try #require(twin.entities[id])
            #expect(other.position == entity.position && other.step == entity.step && other.visibleTo == entity.visibleTo, "\(id)")
        }
        #expect(twin.viewers.mapValues(\.position) == perPlayer.viewers.mapValues(\.position))
        #expect(twin.viewEntries == perPlayer.viewEntries && twin.viewExits == perPlayer.viewExits)
        #expect(twin.tickCount == perPlayer.tickCount && twin.motion == perPlayer.motion)
    }

    @Test("An unknown entity id is known before the lazy spawn, by the spawn's id scheme")
    func entityExistsBeforeSpawn() {
        let settings = VisibilityTestSettings(entityCount: 40)
        let fresh = VisibilityTestState()
        #expect(VisibilityTest.entityExists("e0", in: fresh, settings: settings))
        #expect(VisibilityTest.entityExists("e39", in: fresh, settings: settings))
        for unknown in ["e40", "e-1", "e03", "x3", "e", ""] {
            #expect(!VisibilityTest.entityExists(unknown, in: fresh, settings: settings), "\(unknown)")
        }
        var spawned = VisibilityTestState()
        VisibilityTest.spawnEntitiesIfNeeded(&spawned, settings: settings)
        #expect(VisibilityTest.entityExists("e39", in: spawned, settings: settings))
        #expect(!VisibilityTest.entityExists("e40", in: spawned, settings: settings))
    }

    // The pre-#586 body spawned the entities and then threw; the tick spawns them too, so this
    // can't tell that write apart. That a refused input writes nothing is the core's test
    // (`TwoPhaseHandlerTests`); this one pins the example's outcome.
    @Test("PlaceEntity with an unknown id creates no entity and moves none, and a later valid placement in the same tick applies")
    func unknownPlacementRefusedAlone() async throws {
        let keeper = LandKeeper<VisibilityTestState>(
            definition: VisibilityTest.makeLand(VisibilityTestState.self, settings: VisibilityTestSettings(entityCount: 40)),
            initialState: VisibilityTestState(),
            autoStartLoops: false
        )
        try await keeper.stepTicks(until: { try await keeper.join(playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID(fixed: "s0")) })
        func place(_ id: String, _ position: Position2) async throws {
            let action = PlaceEntityAction(id: id, positions: [position])
            let envelope = ActionEnvelope(typeIdentifier: String(describing: PlaceEntityAction.self), payload: AnyCodable(action))
            _ = try await boundedCall("an action as p0 (\(envelope))") {
                try await keeper.handleActionEnvelope(envelope, playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID(fixed: "s0"))
            }
        }
        // Motion off, so the tick doesn't move the placed entity after its input applies.
        let motion = ActionEnvelope(typeIdentifier: String(describing: SetMotionAction.self), payload: AnyCodable(SetMotionAction(enabled: false)))
        _ = try await boundedCall("an action as p0 (\(motion))") {
            try await keeper.handleActionEnvelope(motion, playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID(fixed: "s0"))
        }
        // Both apply in the next tick, the unknown one first.
        try await place("e999", Position2(x: 20, y: 20))
        try await place("e7", Position2(x: 50, y: 50))
        await keeper.stepTickOnce()
        let state = await keeper.currentState()
        #expect(state.entities.count == 40)
        #expect(state.entities["e999"] == nil)
        #expect(state.entities["e7"]?.position == Position2(x: 50, y: 50))
    }
}
