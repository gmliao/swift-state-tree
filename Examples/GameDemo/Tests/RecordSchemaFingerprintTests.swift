// Every GameDemo land has a record schema fingerprint (#521 D15), so each can record and replay
// (GameServer runs the E2E with recording on); the field-less PlayAction, ShootEvent,
// UpgradeWeaponEvent and ParkEntitiesAction are hashed as they are, not refused. Each value is
// pinned: a change to one means a land's types changed, and its records stop replaying. The
// tracked records hold Hero Defense's current fingerprint, so a type change that moves the pin
// fails here until they are re-recorded.

import Foundation
import GameContent
import SwiftStateTree
import Testing

@Suite("Record schema fingerprint: GameDemo lands")
struct RecordSchemaFingerprintTests {
    @Test("every GameDemo land fingerprints, to its pinned value")
    func everyLandFingerprints() throws {
        let fingerprints: [(land: String, value: String, pinned: String)] = [
            ("hero-defense", try ReevaluationSchemaFingerprint.compute(for: HeroDefense.makeLand()), "0df25863c8632fb6"),
            ("visibility-test", try ReevaluationSchemaFingerprint.compute(for: VisibilityTest.makeLand()), "267dc2ef3d0335c4"),
            (
                "visibility-test broadcast",
                try ReevaluationSchemaFingerprint.compute(for: VisibilityTest.makeLand(VisibilityTestBroadcastState.self)),
                "cc2e49beb441b438"
            ),
            ("resolver-test", try ReevaluationSchemaFingerprint.compute(for: ResolverTest.makeLand().definition), "b3f9fe2ca2424670"),
            ("card-game", try ReevaluationSchemaFingerprint.compute(for: CardGame.makeLand()), "1e311682d1720885"),
        ]
        for entry in fingerprints {
            #expect(entry.value == entry.pinned, "\(entry.land): \(entry.value)")
        }
    }

    @Test("each tracked Hero Defense record holds the land's current fingerprint", arguments: [
        "1-hero-defense.sstr", "2-hero-defense.sstr", "3-hero-defense.sstr",
    ])
    func trackedRecordsMatch(fileName: String) async throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // GameDemo
            .appendingPathComponent("reevaluation-records")
            .appendingPathComponent(fileName)
            .path
        let metadata = try await ReevaluationRecordFile.openSource(filePath: path).getMetadata()
        // The tracked records stay 3.7 through 3.8 (#1326): 3.8 only adds an optional field, and
        // replay accepts every record from `minimumReplayable` on, so they are backward-read
        // fixtures, not re-recorded at each minor.
        func parts(_ version: String?) -> [Int] { (version ?? "").split(separator: ".").compactMap { Int($0) } }
        let recorded = parts(metadata.version)
        let minimum = parts(ReevaluationRecordVersion.minimumReplayable)
        #expect(recorded.count == 2 && recorded[0] == minimum[0] && recorded[1] >= minimum[1], "\(String(describing: metadata.version))")
        #expect(metadata.schemaFingerprint == (try ReevaluationSchemaFingerprint.compute(for: HeroDefense.makeLand())))
    }
}
