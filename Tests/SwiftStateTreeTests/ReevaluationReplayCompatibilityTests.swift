import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeReevaluationMonitor

@Suite("ReevaluationReplayCompatibilityTests", .timeLimit(.minutes(1)))
struct ReevaluationReplayCompatibilityTests {
    @Test("Replay projection emits Hero Defense-compatible live state fields")
    func replayProjectionStateShapeParityContract() throws {
        let snapshotObject: [String: Any] = [
            "players": [
                "p1": [
                    "position": ["x": 10, "y": 20],
                    "health": 99,
                    "maxHealth": 100,
                ],
            ],
            "monsters": [
                "1": [
                    "id": 1,
                    "position": ["x": 10, "y": 20],
                ],
            ],
            "turrets": [
                "1": [
                    "id": 1,
                    "position": ["x": 5, "y": 6],
                ],
            ],
            "base": ["health": 100, "maxHealth": 100],
            "score": 123,
            "currentStateJSON": "legacy-replay-only",
        ]
        let snapshotJSONString = try encodeJSONObjectToString(snapshotObject)
        let stepResult = ReevaluationStepResult(
            tickId: 5,
            stateHash: "abc",
            recordedHash: "abc",
            isMatch: true,
            actualState: AnyCodable(snapshotJSONString)
        )

        let projector = HeroDefenseReplayProjector()
        let projected = try projector.project(stepResult)

        #expect(projected.tickID == 5)
        #expect(projected.stateObject["players"] != nil)
        #expect(projected.stateObject["monsters"] != nil)
        #expect(projected.stateObject["turrets"] != nil)
        #expect(projected.stateObject["base"] != nil)
        #expect(projected.stateObject["score"] != nil)
        #expect(projected.stateObject["currentStateJSON"] == nil)

        let projectedPlayers = projected.stateObject["players"]?.base as? [String: Any]
        let projectedPlayerP1 = projectedPlayers?["p1"] as? [String: Any]
        #expect(projectedPlayerP1?["position"] as? [String: Any] != nil)

        let projectedMonsters = projected.stateObject["monsters"]?.base as? [String: Any]
        let projectedMonster = projectedMonsters?["1"] as? [String: Any]
        #expect(projectedMonster?["position"] as? [String: Any] != nil)

        let projectedTurrets = projected.stateObject["turrets"]?.base as? [String: Any]
        let projectedTurret = projectedTurrets?["1"] as? [String: Any]
        #expect(projectedTurret?["position"] as? [String: Any] != nil)

        let projectedBase = projected.stateObject["base"]?.base as? [String: Any]
        #expect(projectedBase?["health"] as? Int == 100)
        #expect(projected.stateObject["score"]?.base as? Int == 123)
    }

    @Test("Replay projection filters wrapped artifacts per-entity and keeps valid values fields")
    func replayProjectionLegacyWrappedShapeContract() throws {
        let snapshotObject: [String: Any] = [
            "values": [
                "players": [
                    "p1": [
                        "base": [
                            "position": ["x": 10, "y": 20],
                            "health": 99,
                        ],
                    ],
                    "p2": [
                        "position": ["x": 30, "y": 40],
                        "health": 80,
                    ],
                ],
                "monsters": ["1": ["position": ["x": 10, "y": 20]]],
                "turrets": ["1": ["position": ["x": 5, "y": 6]]],
                "base": ["base": ["health": 100, "maxHealth": 100]],
                "score": 7,
            ],
            "currentStateJSON": "legacy-replay-only",
        ]
        let snapshotJSONString = try encodeJSONObjectToString(snapshotObject)
        let stepResult = ReevaluationStepResult(
            tickId: 9,
            stateHash: "hash-9",
            recordedHash: "hash-9",
            isMatch: true,
            actualState: AnyCodable(snapshotJSONString)
        )

        let projector = HeroDefenseReplayProjector()
        let projected = try projector.project(stepResult)

        #expect(projected.tickID == 9)
        #expect(projected.stateObject["players"] != nil)
        #expect(projected.stateObject["monsters"] != nil)
        #expect(projected.stateObject["turrets"] != nil)
        #expect(projected.stateObject["base"] == nil)
        #expect(projected.stateObject["score"]?.base as? Int == 7)
        #expect(projected.stateObject["currentStateJSON"] == nil)

        let projectedPlayers = projected.stateObject["players"]?.base as? [String: Any]
        #expect(projectedPlayers?["p1"] == nil)
        #expect((projectedPlayers?["p2"] as? [String: Any])?["position"] as? [String: Any] != nil)

        let projectedMonsters = projected.stateObject["monsters"]?.base as? [String: Any]
        let projectedTurrets = projected.stateObject["turrets"]?.base as? [String: Any]
        #expect((projectedMonsters?["1"] as? [String: Any])?["position"] as? [String: Any] != nil)
        #expect((projectedTurrets?["1"] as? [String: Any])?["position"] as? [String: Any] != nil)
    }

    @Test("Replay projection keeps emitted server events for visual effects")
    func replayProjectionIncludesEmittedServerEventsContract() throws {
        let snapshotJSONString = try encodeJSONObjectToString(["score": 1])
        let playerShootPayload: [String: Any] = [
            "from": ["v": ["x": 1000, "y": 2000]],
            "to": ["v": ["x": 3000, "y": 4000]],
            "playerID": "p1",
        ]
        let emittedEvent = ReevaluationRecordedServerEvent(
            kind: "serverEvent",
            sequence: 1,
            tickId: 7,
            typeIdentifier: "PlayerShoot",
            payload: AnyCodable(playerShootPayload),
            target: ReevaluationEventTargetRecord(kind: "all", ids: [])
        )
        let stepResult = ReevaluationStepResult(
            tickId: 7,
            stateHash: "hash-7",
            recordedHash: "hash-7",
            isMatch: true,
            actualState: AnyCodable(snapshotJSONString),
            emittedServerEvents: [emittedEvent]
        )

        let projector = HeroDefenseReplayProjector()
        let projected = try projector.project(stepResult)

        #expect(projected.serverEvents.count == 1)
        let eventObject = projected.serverEvents.first?.base as? [String: Any]
        #expect(eventObject?["typeIdentifier"] as? String == "PlayerShoot")
        let payloadWrapped = eventObject?["payload"] as? AnyCodable
        let payload = payloadWrapped?.base as? [String: Any]
        let from = payload?["from"] as? [String: Any]
        #expect(from != nil)
    }

    @Test("Replay projection keeps emitted TurretFire events for turret effects")
    func replayProjectionIncludesTurretFireEventsContract() throws {
        let snapshotJSONString = try encodeJSONObjectToString(["score": 1])
        let turretFirePayload: [String: Any] = [
            "turretID": 2,
            "from": ["v": ["x": 1000, "y": 2000]],
            "to": ["v": ["x": 3000, "y": 4000]],
        ]
        let emittedEvent = ReevaluationRecordedServerEvent(
            kind: "serverEvent",
            sequence: 2,
            tickId: 8,
            typeIdentifier: "TurretFire",
            payload: AnyCodable(turretFirePayload),
            target: ReevaluationEventTargetRecord(kind: "all", ids: [])
        )
        let stepResult = ReevaluationStepResult(
            tickId: 8,
            stateHash: "hash-8",
            recordedHash: "hash-8",
            isMatch: true,
            actualState: AnyCodable(snapshotJSONString),
            emittedServerEvents: [emittedEvent]
        )

        let projector = HeroDefenseReplayProjector()
        let projected = try projector.project(stepResult)

        #expect(projected.serverEvents.count == 1)
        let eventObject = projected.serverEvents.first?.base as? [String: Any]
        #expect(eventObject?["typeIdentifier"] as? String == "TurretFire")
        let payloadWrapped = eventObject?["payload"] as? AnyCodable
        let payload = payloadWrapped?.base as? [String: Any]
        #expect(payload?["turretID"] as? Int == 2)
    }

    @Test("ReevaluationEventTargetRecord round-trip to EventTarget")
    func reevaluationEventTargetRecordToEventTargetRoundTrip() throws {
        // .all
        let allRecord = ReevaluationEventTargetRecord(kind: "all", ids: [])
        if case .all = try allRecord.eventTarget() { } else { Issue.record("Expected .all") }

        // .player
        let playerRecord = ReevaluationEventTargetRecord(kind: "player", ids: ["player-uuid-1"])
        if case .player(let pid) = try playerRecord.eventTarget() {
            #expect(pid.rawValue == "player-uuid-1")
        } else {
            Issue.record("Expected .player(PlayerID)")
        }

        // .players
        let playersRecord = ReevaluationEventTargetRecord(kind: "players", ids: ["a", "b"])
        if case .players(let pids) = try playersRecord.eventTarget() {
            #expect(pids.count == 2)
            #expect(pids[0].rawValue == "a")
            #expect(pids[1].rawValue == "b")
        } else {
            Issue.record("Expected .players([PlayerID])")
        }

        // .client
        let clientRecord = ReevaluationEventTargetRecord(kind: "client", ids: ["client-device-1"])
        if case .client(let cid) = try clientRecord.eventTarget() {
            #expect(cid.rawValue == "client-device-1")
        } else {
            Issue.record("Expected .client(ClientID)")
        }

        // .session
        let sessionRecord = ReevaluationEventTargetRecord(kind: "session", ids: ["session-conn-1"])
        if case .session(let sid) = try sessionRecord.eventTarget() {
            #expect(sid.rawValue == "session-conn-1")
        } else {
            Issue.record("Expected .session(SessionID)")
        }

        // Round-trip: EventTarget -> Record -> eventTarget() (compare by pattern + values)
        let allBack = try ReevaluationEventTargetRecord.from(EventTarget.all).eventTarget()
        if case .all = allBack { } else { Issue.record("Round-trip .all failed") }

        let playerBack = try ReevaluationEventTargetRecord.from(EventTarget.player(PlayerID("p1"))).eventTarget()
        if case .player(let p) = playerBack { #expect(p.rawValue == "p1") } else { Issue.record("Round-trip .player failed") }

        let playersBack = try ReevaluationEventTargetRecord.from(EventTarget.players([PlayerID("p1"), PlayerID("p2")])).eventTarget()
        if case .players(let ps) = playersBack {
            #expect(ps.count == 2 && ps[0].rawValue == "p1" && ps[1].rawValue == "p2")
        } else { Issue.record("Round-trip .players failed") }

        let clientBack = try ReevaluationEventTargetRecord.from(EventTarget.client(ClientID("c1"))).eventTarget()
        if case .client(let c) = clientBack { #expect(c.rawValue == "c1") } else { Issue.record("Round-trip .client failed") }

        let sessionBack = try ReevaluationEventTargetRecord.from(EventTarget.session(SessionID("s1"))).eventTarget()
        if case .session(let s) = sessionBack { #expect(s.rawValue == "s1") } else { Issue.record("Round-trip .session failed") }

        // A target with no recipients converts as it was live.
        let noneBack = try ReevaluationEventTargetRecord.from(EventTarget.players([])).eventTarget()
        if case .players(let ps) = noneBack { #expect(ps.isEmpty) } else { Issue.record("Round-trip empty .players failed") }

        // A form `from(_:)` doesn't write is refused, never widened to .all (#641).
        #expect(throws: ReevaluationRecordContentError.malformedEventTarget(kind: "unknown", idCount: 1)) {
            _ = try ReevaluationEventTargetRecord(kind: "unknown", ids: ["x"]).eventTarget()
        }
        #expect(throws: ReevaluationRecordContentError.malformedEventTarget(kind: "player", idCount: 0)) {
            _ = try ReevaluationEventTargetRecord(kind: "player", ids: []).eventTarget()
        }
    }

    @Test("ReevaluationStepResult recordedServerEvents preserved when projector runs")
    func reevaluationStepResultRecordedServerEventsPreserved() throws {
        let recordedEvent = ReevaluationRecordedServerEvent(
            kind: "serverEvent",
            sequence: 1,
            tickId: 70,
            typeIdentifier: "PlayerShoot",
            payload: AnyCodable(["from": ["v": ["x": 39867, "y": 38980]], "to": ["v": ["x": 20336, "y": 41028]], "playerID": "EF198066-1074-431F-89D0-EA29F257D50C"]),
            target: ReevaluationEventTargetRecord(kind: "all", ids: [])
        )
        let result = ReevaluationStepResult(
            tickId: 70,
            stateHash: "abc",
            recordedHash: "abc",
            isMatch: true,
            actualState: AnyCodable(try encodeJSONObjectToString(["score": 0])),
            emittedServerEvents: [],
            recordedServerEvents: [recordedEvent]
        )
        let projector = HeroDefenseReplayProjector()
        let projected = try projector.project(result)
        #expect(projected.serverEvents.count == 0)
        #expect(result.recordedServerEvents.count == 1)
        #expect(result.recordedServerEvents.first?.typeIdentifier == "PlayerShoot")
    }

    @Test("Replay projection keeps arbitrary emitted server event envelopes")
    func replayProjectionPassesThroughArbitraryServerEventEnvelopeContract() throws {
        let snapshotJSONString = try encodeJSONObjectToString(["score": 1])
        let customPayload: [String: Any] = [
            "label": "fx",
            "count": 3,
        ]
        let emittedEvent = ReevaluationRecordedServerEvent(
            kind: "serverEvent",
            sequence: 3,
            tickId: 10,
            typeIdentifier: "CustomFx",
            payload: AnyCodable(customPayload),
            target: ReevaluationEventTargetRecord(kind: "all", ids: [])
        )
        let stepResult = ReevaluationStepResult(
            tickId: 10,
            stateHash: "hash-10",
            recordedHash: "hash-10",
            isMatch: true,
            actualState: AnyCodable(snapshotJSONString),
            emittedServerEvents: [emittedEvent]
        )

        let projector = HeroDefenseReplayProjector()
        let projected = try projector.project(stepResult)

        #expect(projected.serverEvents.count == 1)
        let eventObject = projected.serverEvents.first?.base as? [String: Any]
        #expect(eventObject?["typeIdentifier"] as? String == "CustomFx")
        let payloadWrapped = eventObject?["payload"] as? AnyCodable
        let payload = payloadWrapped?.base as? [String: Any]
        #expect(payload?["label"] as? String == "fx")
        #expect(payload?["count"] as? Int == 3)
    }

    @Test("Replay runner pipeline preserves tick ordering through service queue")
    func replayRunnerPipelineOrderingContract() async throws {
        let orderedTickIDs: [Int64] = [1, 2, 3, 4]
        let results = try orderedTickIDs.map { tickID in
            let jsonText = try encodeJSONObjectToString(["score": Int(tickID)])
            return ReevaluationStepResult(
                tickId: tickID,
                stateHash: "hash-\(tickID)",
                recordedHash: "hash-\(tickID)",
                isMatch: true,
                actualState: AnyCodable(jsonText)
            )
        }
        let runner = ScriptedRunner(results: results)
        let factory = ScriptedFactory(runner: runner)
        let service = ReevaluationRunnerService(
            factory: factory,
            projectorResolver: { _ in HeroDefenseReplayProjector() }
        )

        service.startVerification(landType: "ordering-contract", recordFilePath: "/tmp/record.json")
        try await waitForTerminalStatus(of: service)

        let queuedTickIDs = service.consumeResults().map(\.tickId)
        #expect(queuedTickIDs == orderedTickIDs)
        #expect(service.getStatus().phase == .completed)
    }

    @Test("Projector failure terminates replay run without completion overwrite")
    func projectorFailureTerminatesRunDeterministically() async throws {
        let results = [
            ReevaluationStepResult(
                tickId: 1,
                stateHash: "hash-1",
                recordedHash: "hash-1",
                isMatch: true,
                actualState: AnyCodable("{}")
            ),
            ReevaluationStepResult(
                tickId: 2,
                stateHash: "hash-2",
                recordedHash: "hash-2",
                isMatch: true,
                actualState: AnyCodable("{}")
            ),
        ]
        let runner = ScriptedRunner(results: results)
        let factory = ScriptedFactory(runner: runner)
        let service = ReevaluationRunnerService(
            factory: factory,
            projectorResolver: { _ in FailingProjector() }
        )

        service.startVerification(landType: "failure-contract", recordFilePath: "/tmp/record.json")
        try await waitForTerminalStatus(of: service)

        let terminalStatus = service.getStatus()
        #expect(terminalStatus.phase == .failed)
        #expect(!terminalStatus.errorMessage.isEmpty)
        #expect(service.consumeResults().isEmpty)
        #expect(await runner.getStepCalls() == 1)
    }

    @Test("Monitor land keeps terminal failed status when projector fails")
    func monitorLandFailureStatusIsTerminalContract() async throws {
        let results = [
            ReevaluationStepResult(
                tickId: 1,
                stateHash: "hash-1",
                recordedHash: "hash-1",
                isMatch: true,
                actualState: AnyCodable("{}")
            ),
        ]
        let runner = ScriptedRunner(results: results)
        let factory = ScriptedFactory(runner: runner)
        let service = ReevaluationRunnerService(
            factory: factory,
            projectorResolver: { _ in FailingProjector() }
        )

        var services = LandServices()
        services.register(service, as: ReevaluationRunnerService.self)

        let keeper = LandKeeper<ReevaluationMonitorState>(
            definition: ReevaluationMonitor.makeLand(),
            initialState: ReevaluationMonitorState(),
            services: services,
            autoStartLoops: false
        )

        let playerID = PlayerID("monitor-player")
        let clientID = ClientID("monitor-client")
        let sessionID = SessionID("monitor-session")
        // A tick land's join completes at its next tick (#954 5c).
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: playerID, clientID: clientID, sessionID: sessionID) }

        // The run starts when the monitor land is created, from its ticket (#366); started
        // here directly, as the land's services factory does.
        service.startVerification(landType: "hero-defense", recordFilePath: "/tmp/replay-monitor-contract.json")

        let failedState = try await waitForTerminalMonitorState(of: keeper, service: service)
        #expect(monitorStateStatus(from: failedState) == ReevaluationStatus.Phase.failed.rawValue)
        #expect(!(monitorStateErrorMessage(from: failedState) ?? "").isEmpty)

        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        let finalState = await keeper.currentState()
        #expect(monitorStateStatus(from: finalState) == ReevaluationStatus.Phase.failed.rawValue)
        #expect(!(monitorStateErrorMessage(from: finalState) ?? "").isEmpty)
        #expect(await runner.getStepCalls() == 1)
    }

    @Test("Replay start rejects schema mismatch")
    func schemaMismatchGuardContract() async throws {
        let definition = makeReevaluationEngineTestDefinition()
        let mismatchedDefinitionID = "mismatched-schema-id"
        let recordingFile = try await createRecordingFile(
            definition: definition,
            landID: "reeval-schema-contract:local",
            metadataLandDefinitionID: mismatchedDefinitionID,
            actions: [5]
        )

        defer {
            try? FileManager.default.removeItem(at: recordingFile)
        }

        do {
            _ = try await ConcreteReevaluationRunner(
                definition: definition,
                initialState: ReevaluationEngineTestState(),
                recordFilePath: recordingFile.path
            )
            Issue.record("Expected schema mismatch error, but replay run succeeded")
        } catch {
            #expect(
                hasSchemaMismatchErrorSignature(error),
                "Schema mismatch should fail with a deterministic error signature (domain/code)"
            )
            #expect(
                hasSchemaMismatchContext(
                    error,
                    expectedRecordedLandDefinitionID: mismatchedDefinitionID,
                    expectedRuntimeLandDefinitionID: definition.id
                ),
                "Schema mismatch should carry deterministic mismatch context (recorded/runtime definition IDs)"
            )
        }
    }

    @Test("Replay runner rejects missing schema in strict mode deterministically")
    func missingSchemaMismatchGuardContract() async throws {
        let definition = makeReevaluationEngineTestDefinition()
        let recordingFile = try await createRecordingFile(
            definition: definition,
            landID: "reeval-schema-missing-contract:local",
            metadataLandDefinitionID: nil,
            actions: [5]
        )

        defer {
            try? FileManager.default.removeItem(at: recordingFile)
        }

        do {
            _ = try await ConcreteReevaluationRunner(
                definition: definition,
                initialState: ReevaluationEngineTestState(),
                recordFilePath: recordingFile.path
            )
            Issue.record("Expected schema mismatch error for missing record schema, but replay run succeeded")
        } catch {
            #expect(
                hasSchemaMismatchErrorSignature(error),
                "Missing record schema should fail with deterministic schema mismatch signature"
            )
            guard case let .schemaMismatch(expected, recorded)? = (error as? ReevaluationReplayCompatibilityError) else {
                Issue.record("Expected ReevaluationReplayCompatibilityError.schemaMismatch")
                return
            }
            #expect(expected == definition.id)
            #expect(recorded == nil)
        }
    }

    @Test("Replay runner rejects land type mismatch deterministically")
    func landTypeMismatchGuardContract() async throws {
        let definition = makeReevaluationEngineTestDefinition()
        let recordingFile = try await createRecordingFile(
            definition: definition,
            landID: "reeval-landtype-contract:local",
            metadataLandType: "other-land-type",
            metadataLandDefinitionID: definition.id,
            actions: [1]
        )

        defer {
            try? FileManager.default.removeItem(at: recordingFile)
        }

        do {
            _ = try await ConcreteReevaluationRunner(
                definition: definition,
                initialState: ReevaluationEngineTestState(),
                recordFilePath: recordingFile.path
            )
            Issue.record("Expected landType mismatch error, but replay run succeeded")
        } catch {
            #expect(
                hasLandTypeMismatchErrorSignature(error),
                "Land type mismatch should fail with deterministic error signature (domain/code)"
            )
            guard case let .landTypeMismatch(expected, actual)? = (error as? ReevaluationReplayCompatibilityError) else {
                Issue.record("Expected ReevaluationReplayCompatibilityError.landTypeMismatch")
                return
            }
            #expect(expected == definition.id)
            #expect(actual == "other-land-type")
        }
    }

    @Test("Replay runner rejects record version mismatch deterministically")
    func recordVersionMismatchGuardContract() async throws {
        let definition = makeReevaluationEngineTestDefinition()
        let recordingFile = try await createRecordingFile(
            definition: definition,
            landID: "reeval-version-contract:local",
            metadataLandDefinitionID: definition.id,
            metadataVersion: "1.0",
            actions: [1]
        )

        defer {
            try? FileManager.default.removeItem(at: recordingFile)
        }

        do {
            _ = try await ConcreteReevaluationRunner(
                definition: definition,
                initialState: ReevaluationEngineTestState(),
                recordFilePath: recordingFile.path,
                requiredRecordVersion: "2.0"
            )
            Issue.record("Expected record version mismatch error, but replay run succeeded")
        } catch {
            #expect(
                hasRecordVersionMismatchErrorSignature(error),
                "Record version mismatch should fail with deterministic error signature (domain/code)"
            )
            guard case let .recordVersionMismatch(expected, recorded)? = (error as? ReevaluationReplayCompatibilityError) else {
                Issue.record("Expected ReevaluationReplayCompatibilityError.recordVersionMismatch")
                return
            }
            #expect(expected == "2.0")
            #expect(recorded == "1.0")
        }
    }
}

@Suite("Re-evaluation record version minor compatibility")
struct ReevaluationRecordVersionCompatibilityTests {
    private func runner(
        recorded: String,
        required: String?,
        recordsSyncStream: Bool?
    ) async throws -> ConcreteReevaluationRunner<ReevaluationEngineTestState> {
        let definition = makeReevaluationEngineTestDefinition()
        let recordingFile = try await createRecordingFile(
            definition: definition,
            landID: "reeval-version-\(recorded)-\(required ?? "default"):local",
            metadataLandDefinitionID: definition.id,
            metadataVersion: recorded,
            recordsSyncStream: recordsSyncStream,
            actions: [1, 2]
        )
        defer { try? FileManager.default.removeItem(at: recordingFile) }
        return try await ConcreteReevaluationRunner(
            definition: definition,
            initialState: ReevaluationEngineTestState(),
            recordFilePath: recordingFile.path,
            requiredRecordVersion: required
        )
    }

    @Test("A current record with an empty sync stream is read by a runner that requires an earlier minor")
    func currentRecordOnRunnerRequiringEarlierMinor() async throws {
        let runner = try await runner(recorded: ReevaluationRecordVersion.current, required: "3.0", recordsSyncStream: true)
        // Recorded and empty: reported as recorded with 0 outputs, never as absent.
        #expect(runner.syncStreamPresence == .recorded(outputs: 0, markers: 0))
        try await runner.prepare()
        var steps = 0
        while let result = try await runner.step() {
            #expect(result.isMatch, "tick \(result.tickId): the state-hash check still runs")
            steps += 1
        }
        #expect(steps > 0)
    }

    @Test("A record older than 2.5 is rejected when opened, whatever version the runner requires (#154)", arguments: [nil, "2.5"] as [String?])
    func oldRecordOnNewRunner(required: String?) async throws {
        for old in ["2.0", "2.4"] {
            await #expect(throws: ReevaluationRecordVersionError.unsupported(recorded: old, minimum: "2.5")) {
                _ = try await runner(recorded: old, required: required, recordsSyncStream: true)
            }
        }
    }

    @Test("A record made with in-turn sync off reports the sync stream absent, with the reason")
    func inTurnOffRecord() async throws {
        let runner = try await runner(recorded: ReevaluationRecordVersion.current, required: nil, recordsSyncStream: false)
        #expect(runner.syncStreamPresence == .absent(reason: "recorded with in-turn sync off"))
    }

    /// 2.5 and 2.6 are still read, but a record before 3.6 has no schema fingerprint, so the
    /// runner refuses it before the first step (#521 D15), whatever version it requires.
    @Test("A record before 3.6 is refused by the runner as having no schema fingerprint", arguments: [nil, "2.5"] as [String?])
    func recordWithoutFingerprintIsRefused(required: String?) async throws {
        for old in ["2.5", "2.6", "3.4", "3.5"] where required == nil || old.hasPrefix("2.") {
            do {
                _ = try await runner(recorded: old, required: required, recordsSyncStream: true)
                Issue.record("\(old): expected the record to be refused")
            } catch ReevaluationReplayCompatibilityError.schemaFingerprintMissing(let recorded) {
                #expect(recorded == old)
                #expect((ReevaluationReplayCompatibilityError.schemaFingerprintMissing(recordedVersion: recorded) as NSError).code == 2005)
            }
        }
    }

    /// Without a required version the runner still refuses a version it can't read: the
    /// fingerprint check refuses it first (#835 review).
    @Test("A record whose version is malformed or newer than this build reads is refused by a runner that requires none", arguments: ["bogus", "3.8.1", "3.9", "4.0"])
    func unreadableVersionIsRefused(recorded: String) async throws {
        do {
            _ = try await runner(recorded: recorded, required: nil, recordsSyncStream: true)
            Issue.record("\(recorded): expected the record to be refused")
        } catch ReevaluationReplayCompatibilityError.recordVersionMismatch(let expected, let actual) {
            #expect(expected == ReevaluationRecordVersion.current)
            #expect(actual == recorded)
        }
    }

    @Test("A different major version fails")
    func majorMismatch() async throws {
        await #expect(throws: ReevaluationReplayCompatibilityError.self) {
            _ = try await runner(recorded: "3.0", required: "2.5", recordsSyncStream: true)
        }
    }
}

private enum ReevaluationReplayCompatibilityTestError: Error {
    case reevaluationRecorderUnavailable
}

private func encodeJSONObjectToString(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    guard let text = String(data: data, encoding: .utf8) else {
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }
    return text
}

private func hasSchemaMismatchErrorSignature(_ error: Error) -> Bool {
    guard let compatibilityError = error as? ReevaluationReplayCompatibilityError else {
        return false
    }

    let nsError = compatibilityError as NSError
    let hasExpectedNSErrorSignature =
        nsError.domain == ReevaluationReplayCompatibilityError.errorDomain &&
        nsError.code == 2002

    guard hasExpectedNSErrorSignature else {
        return false
    }

    if case .schemaMismatch = compatibilityError {
        return true
    }
    return false
}

private func hasLandTypeMismatchErrorSignature(_ error: Error) -> Bool {
    guard let compatibilityError = error as? ReevaluationReplayCompatibilityError else {
        return false
    }

    let nsError = compatibilityError as NSError
    let hasExpectedNSErrorSignature =
        nsError.domain == ReevaluationReplayCompatibilityError.errorDomain &&
        nsError.code == 2001

    guard hasExpectedNSErrorSignature else {
        return false
    }

    if case .landTypeMismatch = compatibilityError {
        return true
    }
    return false
}

private func hasRecordVersionMismatchErrorSignature(_ error: Error) -> Bool {
    guard let compatibilityError = error as? ReevaluationReplayCompatibilityError else {
        return false
    }

    let nsError = compatibilityError as NSError
    let hasExpectedNSErrorSignature =
        nsError.domain == ReevaluationReplayCompatibilityError.errorDomain &&
        nsError.code == 2003

    guard hasExpectedNSErrorSignature else {
        return false
    }

    if case .recordVersionMismatch = compatibilityError {
        return true
    }
    return false
}

private func hasSchemaMismatchContext(
    _ error: Error,
    expectedRecordedLandDefinitionID: String,
    expectedRuntimeLandDefinitionID: String
) -> Bool {
    guard case let .schemaMismatch(runtimeID, recordedID)? = (error as? ReevaluationReplayCompatibilityError) else {
        return false
    }

    return recordedID == expectedRecordedLandDefinitionID && runtimeID == expectedRuntimeLandDefinitionID
}

private func createRecordingFile(
    definition: LandDefinition<ReevaluationEngineTestState>,
    landID: String,
    metadataLandType: String? = nil,
    metadataLandDefinitionID: String?,
    metadataVersion: String = "1.0",
    recordsSyncStream: Bool? = nil,
    actions: [Int]
) async throws -> URL {
    let expectedSeed = DeterministicSeed.fromLandID(landID)
    let recordingFile = uniqueFixtureFileURL(prefix: "reeval-replay-compat", ext: "json")

    let keeper = LandKeeper<ReevaluationEngineTestState>(
        definition: definition,
        initialState: ReevaluationEngineTestState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false
    )

    guard let recorder = await keeper.getReevaluationRecorder() else {
        throw ReevaluationReplayCompatibilityTestError.reevaluationRecorderUnavailable
    }

    let metadata = ReevaluationRecordMetadata(
        landID: landID,
        landType: metadataLandType ?? definition.id,
        createdAt: stableFixtureDate,
        metadata: [:],
        landDefinitionID: metadataLandDefinitionID,
        initialStateHash: nil,
        landConfig: ["autoStartLoops": AnyCodable(false)],
        rngSeed: expectedSeed,
        ruleVariantId: nil,
        ruleParams: nil,
        version: metadataVersion,
        extensions: nil,
        recordsSyncStream: recordsSyncStream
    )
    await recorder.setMetadata(metadata)

    let playerID = PlayerID("contract-player")
    let clientID = ClientID("contract-client")
    let sessionID = SessionID("contract-session")
    // A tick land's join completes at its next tick (#954 5c).
    try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: playerID, clientID: clientID, sessionID: sessionID) }

    for amount in actions {
        let action = ReevaluationAddAction(amount: amount)
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: ReevaluationAddAction.self),
            payload: AnyCodable(action)
        )
        _ = try await keeper.handleActionEnvelope(
            envelope,
            playerID: playerID,
            clientID: clientID,
            sessionID: sessionID
        )
        await keeper.stepTickOnce()
    }

    if FileManager.default.fileExists(atPath: recordingFile.path) {
        try FileManager.default.removeItem(at: recordingFile)
    }
    try await recorder.save(to: recordingFile.path)
    if metadataVersion != ReevaluationRecordVersion.current {
        try relabelRecordVersion(atPath: recordingFile.path, to: metadataVersion)
    }
    return recordingFile
}

/// Rewrites a saved record's `recordMetadata.version`, to build an older-format record from a
/// live recording: the recorder always stamps the version this build writes.
func relabelRecordVersion(atPath path: String, to version: String?) throws {
    try ReevaluationRecordFile.convertToJSONViewForTesting(atPath: path)
    let url = URL(fileURLWithPath: path)
    var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    var metadata = try #require(root["recordMetadata"] as? [String: Any])
    metadata["version"] = version
    root["recordMetadata"] = metadata
    try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]).write(to: url)
}

private final class ScriptedFactory: ReevaluationTargetFactory, @unchecked Sendable {
    private let runner: ScriptedRunner

    init(runner: ScriptedRunner) {
        self.runner = runner
    }

    func createRunner(landType _: String, recordFilePath _: String) async throws -> any ReevaluationRunnerProtocol {
        runner
    }
}

private actor ScriptedRunner: ReevaluationRunnerProtocol {
    /// This runner doesn't check OnInitialize.
    func initializeVerification() async -> ReevaluationEngine.InitializeVerification { .notRecorded }

    nonisolated let maxTickId: Int64
    private let results: [ReevaluationStepResult]
    private var index = 0
    private var stepCalls = 0

    init(results: [ReevaluationStepResult]) {
        self.results = results
        self.maxTickId = results.last?.tickId ?? 0
    }

    func prepare() async throws {}

    func step() async throws -> ReevaluationStepResult? {
        stepCalls += 1
        guard index < results.count else {
            return nil
        }

        let result = results[index]
        index += 1
        return result
    }

    func getStepCalls() -> Int {
        stepCalls
    }
}

private struct FailingProjector: ReevaluationReplayProjecting {
    enum Failure: Error {
        case projectionFailed
    }

    func project(_ result: ReevaluationStepResult) throws -> ProjectedReplayFrame {
        _ = result
        throw Failure.projectionFailed
    }
}

/// Waits for the service's verification run to end, then requires a terminal status. It awaits
/// the run's task instead of polling the status, so a loaded machine can't time it out; once the
/// task has ended, nothing can change the status, so a terminal status read here is final.
private func waitForTerminalStatus(of service: ReevaluationRunnerService) async throws {
    let task = try #require(service.verificationTaskForTesting(), "no verification run was started")
    await task.value
    let phase = service.getStatus().phase
    try #require(phase == .completed || phase == .failed, "phase=\(phase.rawValue)")
}

/// Steps the monitor land once; waits for the run to end; then steps once more, so the tick
/// copies the terminal status into the state.
private func waitForTerminalMonitorState(
    of keeper: LandKeeper<ReevaluationMonitorState>,
    service: ReevaluationRunnerService
) async throws -> ReevaluationMonitorState {
    await keeper.stepTickOnce()
    try await waitForTerminalStatus(of: service)
    await keeper.stepTickOnce()
    return await keeper.currentState()
}

private func monitorStateStatus(from state: ReevaluationMonitorState) -> String? {
    monitorStateSnapshotValue(from: state, key: "status")?.stringValue
}

private func monitorStateErrorMessage(from state: ReevaluationMonitorState) -> String? {
    monitorStateSnapshotValue(from: state, key: "errorMessage")?.stringValue
}

private func monitorStateSnapshotValue(from state: ReevaluationMonitorState, key: String) -> SnapshotValue? {
    (try? state.broadcastSnapshot(dirtyFields: nil))?.values[key]
}

private let stableFixtureDate = Date(timeIntervalSince1970: 1_700_000_000)

/// A fresh temp file per call (#1174): tests that share a land ID, or runs of the suite in
/// parallel processes, never write the same file.
private func uniqueFixtureFileURL(prefix: String, ext: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).\(ext)")
}
