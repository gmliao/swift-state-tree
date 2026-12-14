// Tests/SwiftStateTreeTests/VerifierRecordCodecTests.swift
//
// The offline verifier (`ReevaluationEngine.run`) compares each recorded server event with the
// one the replay emitted (#633). The recorded payload is a tree in the record's form, as
// `CanonicalMessagePack` wrote it: `Data` as an array of bytes. The emitted payload is the typed
// value. (A `Date`, `URL` or `Decimal` can't be a server event field: none is plain data.) The
// comparison puts the emitted payload in the record's form first, so an event with such fields
// matches on both record forms (a saved record and its JSON view).

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct VerifierCodecState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0
}

/// `blob` is the field a JSON comparison of the typed value and the recorded tree tells apart;
/// `ratio` (an integral `Double`) and `count` are controls that compare equal either way.
@Payload
struct VerifierCodecEvent: ServerEventPayload {
    let blob: Data
    let ratio: Double
    let count: Int
}

/// A `Data` alone, for the public classifier.
@Payload
struct VerifierBlobEvent: ServerEventPayload {
    let blob: Data
}

/// A `Double` alone, for the sign of zero: a saved record keeps it, the JSON view writes `-0`,
/// which reads back as `0`.
@Payload
struct VerifierZeroEvent: ServerEventPayload {
    let zero: Double
}

/// An integral `Double` far from zero, for the JSON view's integer read (#628): `JSONDecoder`
/// reads the view's `1e+19` as an integer where one fits, so the record's tree holds an integer
/// and the emitted `Double` writes as `1e+19`.
@Payload
struct VerifierBigDoubleEvent: ServerEventPayload {
    let big: Double
}

let verifierCodecEvent = VerifierCodecEvent(
    blob: Data([0, 1, 254, 255]),
    ratio: 2.0,
    count: 7
)

/// OnInitialize and each tick emit `events`, in order, to everyone.
private func makeVerifierCodecLand(emitting events: [any ServerEventPayload]) -> LandDefinition<VerifierCodecState> {
    Land("verifier-codec", using: VerifierCodecState.self) {
        Rules {}
        Lifetime {
            OnInitialize { _, ctx in
                for event in events { ctx.emitEvent(event, to: .all) }
            }
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                for event in events { ctx.emitEvent(event, to: .all) }
            }
        }
        ServerEvents {
            Register(VerifierCodecEvent.self)
            Register(VerifierBlobEvent.self)
            Register(VerifierZeroEvent.self)
            Register(VerifierBigDoubleEvent.self)
        }
    }
}

private let verifierCodecLandID = "verifier-codec:local"

/// The record formats the verifier reads.
enum VerifierRecordForm: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case saved
    case jsonView
    var testDescription: String { rawValue }
}

/// A directory of its own for one recording, removed by the caller.
private func tempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("verifier-codec-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Runs OnInitialize and one tick of the land live with recording on, and returns the record's
/// path in `form`.
private func recordOneTick(emitting events: [any ServerEventPayload], form: VerifierRecordForm, in directory: URL) async throws -> String {
    let keeper = LandKeeper<VerifierCodecState>(
        definition: makeVerifierCodecLand(emitting: events),
        initialState: VerifierCodecState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false,
        landID: verifierCodecLandID
    )
    let recorder = try #require(await keeper.getReevaluationRecorder())
    await keeper.awaitInitialization()
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: verifierCodecLandID,
        landType: "verifier-codec",
        createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        metadata: [:],
        landDefinitionID: "verifier-codec",
        rngSeed: await keeper.getRngSeed()
    ))
    await keeper.stepTickOnce()
    await keeper.waitForRecorderSubmissionsForTesting()
    let saved = directory.appendingPathComponent("record.sstr").path
    try await recorder.save(to: saved)
    guard form == .jsonView else { return saved }
    let json = directory.appendingPathComponent("record.json").path
    try ReevaluationRecordFile.jsonView(ofRecordData: Data(contentsOf: URL(fileURLWithPath: saved)))
        .write(to: URL(fileURLWithPath: json))
    return json
}

/// Records `live`, then verifies a replay whose land emits `replayed` (by default the same events).
private func verify(
    live: [any ServerEventPayload],
    replayed: [any ServerEventPayload]? = nil,
    form: VerifierRecordForm
) async throws -> ReevaluationEngine.RunResult {
    let directory = try tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = try await recordOneTick(emitting: live, form: form, in: directory)
    return try await ReevaluationEngine.run(
        definition: makeVerifierCodecLand(emitting: replayed ?? live),
        initialState: VerifierCodecState(),
        recordFilePath: path
    )
}

/// Whether OnInitialize's verification failed.
private func initializeFailed(_ result: ReevaluationEngine.RunResult) -> Bool {
    if case .failed = result.initialize { return true }
    return false
}

@Suite("The offline verifier compares server events in the record's form (#633)")
struct VerifierRecordCodecTests {
    @Test("A replayed event with Data and integral Double fields matches its record, from each record form",
          arguments: VerifierRecordForm.allCases)
    func eventsMatchTheirRecord(form: VerifierRecordForm) async throws {
        let result = try await verify(live: [verifierCodecEvent], form: form)
        #expect(result.serverEventMismatches.isEmpty, "\(form): \(result.serverEventMismatches.map(\.tickId))")
        #expect(result.serverEventVerification == .passed, "\(form)")
        #expect(result.initialize == .passed, "\(form): OnInitialize's events")
    }

    @Test("A -0.0: a saved record matches; the JSON view, which lost the sign, reports the tick (the stated JSON view limit)",
          arguments: VerifierRecordForm.allCases)
    func negativeZero(form: VerifierRecordForm) async throws {
        let result = try await verify(live: [VerifierZeroEvent(zero: -0.0)], form: form)
        #expect(result.serverEventMismatches.map(\.tickId) == (form == .saved ? [] : [0]), "\(form)")
        #expect(initializeFailed(result) == (form == .jsonView), "\(form): \(result.initialize)")
    }

    /// The JSON view's integer read (#628's Review, #1540): an integral `Double` of 2^53 or more is
    /// read back by `JSONDecoder` as an integer (an `Int` below 2^63, a `UInt64` up to 2^64), so the
    /// record's tree holds digits where the emitted `Double` writes `1e+19`. The comparison puts
    /// both sides' large integral `Double`s in that integer form, so both record forms match; a
    /// `Double` past `UInt64` (1e30) stays a `Double` on both.
    @Test("An integral Double of 2^53 or more matches on a saved record and on its JSON view (#1540)",
          arguments: VerifierRecordForm.allCases, [9_007_199_254_740_990.0, 9.0e15, 9.1e15, 9_007_199_254_740_994.0, 1e16, 1e17, -1e17, -9.1e15, 9.2e18, 1e19, 1.8e19, 1e30, -1e30])
    func largeIntegralDouble(form: VerifierRecordForm, value: Double) async throws {
        let result = try await verify(live: [VerifierBigDoubleEvent(big: value)], form: form)
        #expect(result.serverEventMismatches.isEmpty, "\(form) \(value): \(result.serverEventMismatches.map(\.tickId))")
    }

    @Test("A replay that differs from the live run in a large integral Double is still reported, on both forms (#1540)",
          arguments: VerifierRecordForm.allCases)
    func largeIntegralDoubleDivergenceIsReported(form: VerifierRecordForm) async throws {
        let result = try await verify(
            live: [VerifierBigDoubleEvent(big: 1e17)],
            replayed: [VerifierBigDoubleEvent(big: 1e17.nextUp)],
            form: form
        )
        #expect(result.serverEventMismatches.map(\.tickId) == [0], "\(form)")
    }

    @Test("On a saved record, a replay that differs from the live run only in the sign of zero is reported",
          arguments: [(-0.0, 0.0), (0.0, -0.0)])
    func signOfZeroDivergenceIsReported(live: Double, replayed: Double) async throws {
        let result = try await verify(
            live: [VerifierZeroEvent(zero: live)],
            replayed: [VerifierZeroEvent(zero: replayed)],
            form: .saved
        )
        #expect(result.serverEventMismatches.map(\.tickId) == [0])
        #expect(initializeFailed(result), "\(result.initialize)")
    }

    @Test("The public classifier: a recorded tree against a typed replayed payload that differs only in sequence passes ignoring sequence; a payload difference fails")
    func classifierTakesARecordTreeAndTypedValues() throws {
        let typed = AnyCodable(VerifierBlobEvent(blob: Data([0, 1, 254, 255])))
        // The record reader's form: `CanonicalMessagePack` written and read back as a tree.
        let tree = try CanonicalMessagePack.decode(AnyCodable.self, from: CanonicalMessagePack.encode(typed))
        let other = AnyCodable(VerifierBlobEvent(blob: Data([0, 1, 254])))
        func event(_ payload: AnyCodable, sequence: Int64) -> ReevaluationRecordedServerEvent {
            ReevaluationRecordedServerEvent(
                kind: "serverEvent", sequence: sequence, tickId: 0, typeIdentifier: "VerifierBlob",
                payload: payload, target: ReevaluationEventTargetRecord(kind: "all", ids: [])
            )
        }
        let sequenceOnly = ReevaluationEngine.classifyServerEventMismatches(
            [(tickId: 0, expected: [event(tree, sequence: 1)], actual: [event(typed, sequence: 2)])],
            watermarkedTicks: []
        )
        #expect(sequenceOnly == .passedIgnoringSequence(ticks: [0]))
        let payloadDiffers = ReevaluationEngine.classifyServerEventMismatches(
            [(tickId: 0, expected: [event(tree, sequence: 1)], actual: [event(other, sequence: 2)])],
            watermarkedTicks: []
        )
        #expect(payloadDiffers == .failed(ticks: [0]))
    }
}
