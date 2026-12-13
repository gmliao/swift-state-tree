// A recorded action or client event whose payload carries Foundation `Date`, `Data` or `URL`
// values replays to what the live handler applied (#709). The record keeps each input's raw
// payload bytes and replay decodes from them (#700 K1a, #835; #1156), so nothing re-encodes the
// value through another codec. `Date` and `URL` aren't plain data in a payload, so the rows
// store a `Double` and a `String` and go through the real Foundation `Codable` forms on the wire
// (`Wire`); `Data` is stored directly.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTesting
import SwiftStateTreeTestSupport

@Payload
struct FoundationIntAction: ActionPayload {
    typealias Response = ReplayDecodeResponse
    let v: Int
}

/// A date on the wire as Foundation's `Date` encodes it; stored as seconds since 1970.
@Payload
struct FoundationDateAction: ActionPayload {
    typealias Response = ReplayDecodeResponse
    let v: Double
}

@Payload
struct FoundationDataAction: ActionPayload {
    typealias Response = ReplayDecodeResponse
    let v: Data
}

/// A URL on the wire as Foundation's `URL` encodes it; stored as its absolute string.
@Payload
struct FoundationURLAction: ActionPayload {
    typealias Response = ReplayDecodeResponse
    let v: String
}

/// A client event carrying a date, on the wire as Foundation's `Date` encodes it.
@Payload
struct FoundationDateEvent: ClientEventPayload {
    let v: Double
}

/// One field `v` in a Foundation type's own `Codable` form.
private struct Wire<T: Codable>: Codable {
    let v: T
}

extension FoundationDateAction {
    init(from decoder: Decoder) throws { v = try Wire<Date>(from: decoder).v.timeIntervalSince1970 }
    func encode(to encoder: Encoder) throws { try Wire(v: Date(timeIntervalSince1970: v)).encode(to: encoder) }
}

extension FoundationDateEvent {
    init(from decoder: Decoder) throws { v = try Wire<Date>(from: decoder).v.timeIntervalSince1970 }
    func encode(to encoder: Encoder) throws { try Wire(v: Date(timeIntervalSince1970: v)).encode(to: encoder) }
}

extension FoundationURLAction {
    init(from decoder: Decoder) throws { v = try Wire<URL>(from: decoder).v.absoluteString }
    func encode(to encoder: Encoder) throws {
        guard let url = URL(string: v) else {
            throw EncodingError.invalidValue(v, .init(codingPath: encoder.codingPath, debugDescription: "not a URL"))
        }
        try Wire(v: url).encode(to: encoder)
    }
}

private let foundationLandID = "replay-foundation:local"

private func foundationLand() -> LandDefinition<ReplayDecodeState> {
    Land("replay-foundation", using: ReplayDecodeState.self) {
        ClientEvents { Register(FoundationDateEvent.self) }
        Rules {
            HandleAction(FoundationIntAction.self) { state, action, _ in
                state.hits.append("int:\(action.v)")
                return ReplayDecodeResponse(count: state.hits.count)
            }
            HandleAction(FoundationDateAction.self) { state, action, _ in
                state.hits.append("date:\(action.v)")
                return ReplayDecodeResponse(count: state.hits.count)
            }
            HandleAction(FoundationDataAction.self) { state, action, _ in
                state.hits.append("data:\(action.v.base64EncodedString())")
                return ReplayDecodeResponse(count: state.hits.count)
            }
            HandleAction(FoundationURLAction.self) { state, action, _ in
                state.hits.append("url:\(action.v)")
                return ReplayDecodeResponse(count: state.hits.count)
            }
            HandleEvent(FoundationDateEvent.self) { state, event, _ in
                state.hits.append("event:\(event.v)")
            }
        }
        Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
    }
}

@Suite("A recorded payload with Foundation Date, Data and URL values replays as applied (#709)", .timeLimit(.minutes(1)))
struct ReplayFoundationPayloadTests {
    @Test("Each field replays to the live value, from the saved record and from its JSON view")
    func foundationFieldsReplayAsApplied() async throws {
        let land = try await KeeperTestHarness(
            foundationLand(), initialState: ReplayDecodeState(), landID: foundationLandID, recording: true)
        let keeper = land.keeper
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let date = 1_800_000_000.0
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: foundationLandID,
            landType: "replay-foundation",
            createdAt: Date(timeIntervalSince1970: date),
            metadata: [:],
            landDefinitionID: "replay-foundation",
            rngSeed: await keeper.getRngSeed()
        ))
        try await land.join("p", client: "c")

        _ = try await land.send(FoundationIntAction(v: 7), from: "p", client: "c")
        _ = try await land.send(FoundationDateAction(v: date), from: "p", client: "c")
        _ = try await land.send(FoundationDataAction(v: Data([1, 2, 255])), from: "p", client: "c")
        _ = try await land.send(FoundationURLAction(v: "https://example.com/x"), from: "p", client: "c")
        try await keeper.handleClientEvent(AnyClientEvent(FoundationDateEvent(v: date)),
                                           playerID: PlayerID("p"), clientID: ClientID("c"), sessionID: SessionID("c"))
        try await land.advance(ticks: 1)
        await keeper.waitForRecorderSubmissionsForTesting()

        let live = await keeper.currentState().hits
        #expect(live == ["int:7", "date:1800000000.0", "data:AQL/", "url:https://example.com/x", "event:1800000000.0"],
                "the live handlers applied every field")

        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("replay-foundation-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await recorder.save(to: path)

        let saved = try ReevaluationRecordFile.openSource(filePath: path)
        let view = try JSONReevaluationSource(
            data: ReevaluationRecordFile.jsonView(ofRecordData: Data(contentsOf: URL(fileURLWithPath: path))))
        for (name, source) in [("saved record", saved as any ReevaluationSource), ("JSON view", view)] {
            // The replay keeper is built from the record; the harness drives live keepers only.
            let replay = LandKeeper<ReplayDecodeState>( // keeper-entry: allow a reevaluation keeper replaying the record (#709)
                reevaluating: foundationLand(),
                initialState: ReplayDecodeState(),
                source: source
            )
            try await stepRecordedTicks(replay, source)
            let replayed = await replay.currentState().hits
            #expect(replayed == live, "\(name): replay applied \(replayed), live applied \(live)")
        }
    }
}
