// Tests/SwiftStateTreeTransportTests/AdapterErasureGoldenTests.swift
//
// Golden pins for the adapter actor's erasure (#1097 step 8, B2 plan §4.3 commit 1). One scripted
// land runs through the adapter in each encoding: a join, a tick, a second join, a tick, a third
// join whose player already has a per-player value (its first sync carries it), a tick, a leave
// and a tick after it. Every tick makes broadcast, per-player and event changes. The test pins every frame each
// session gets (the first sync's bytes in full, the rest by hash) and the recorded sync stream's
// digests. Recorded at main before the erasure; the erasure must not change a byte.
//
// Frames are canonical (`CanonicalPatchOrder`), so their bytes don't depend on dictionary order.
// Sessions are compared one by one: two sessions' frames may interleave differently.
// The sync tables (broadcast and per-player) and typed leaf values are pinned on, so the build
// job's variant with the tables off runs the same path.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct ErasureGoldenState: StateNodeProtocol {
    @Sync(.broadcast) var ticks: Int = 0
    @Sync(.broadcast) var board: [String: Int] = [:]
    @Sync(.perPlayerSlice()) var scores: [PlayerID: Int] = [:]
    @Sync(.serverOnly) var hidden: Int = 0
    init() {}
}

@Payload
struct ErasureGoldenNotice: ServerEventPayload {
    let tick: Int
    init(tick: Int) { self.tick = tick }
}

private func makeErasureGoldenLand() -> LandDefinition<ErasureGoldenState> {
    Land("erasure-golden", using: ErasureGoldenState.self) {
        AccessControl { UnverifiedTakeover() }
        ServerEvents { Register(ErasureGoldenNotice.self) }
        Rules {
            OnJoin { state, ctx in state.scores[ctx.playerID] = 5 }
            OnLeave { state, ctx in state.scores.removeValue(forKey: ctx.playerID) }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                state.hidden += 7
                state.board["t\(state.ticks)"] = state.ticks * 10
                if state.ticks > 1 { state.board.removeValue(forKey: "t\(state.ticks - 1)") }
                // A seat for p3 before it joins: its first sync then carries a per-player value.
                if state.ticks == 1 { state.scores[PlayerID("p3")] = 100 }
                // Each player's score moves by a different amount, so a per-player diff that
                // read another player's (or the broadcast) box would show.
                for (index, player) in state.scores.keys.sorted(by: { $0.rawValue < $1.rawValue }).enumerated() {
                    state.scores[player, default: 0] += state.ticks * (index + 1)
                }
                ctx.emitEvent(ErasureGoldenNotice(tick: state.ticks), to: .all)
                ctx.requestSyncNow()
            }
        }
    }
}

private actor ErasureGoldenTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var sent: [(target: String, data: Data)] = []
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sent.append(("\(target)", message))
    }
    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates { sent.append(("\(target)", data)) }
    }
}

/// Runs the script in one encoding and returns its summary: per session, the first frame's bytes
/// (base64) and every frame's FNV-1a 64 hash; then the sync stream's entries.
private func erasureGoldenSummary(_ encoding: InTurnEncoding) async throws -> String {
    var config = TransportEnvConfig(enableDirtyTracking: true, useSnapshotForSync: false, syncStrategy: .delta, profilingConfig: nil)
    config.useSyncTables = true
    config.perPlayerSyncTables = true
    config.typedLeafValues = true
    let keeper = LandKeeper<ErasureGoldenState>(
        definition: makeErasureGoldenLand(),
        initialState: ErasureGoldenState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false
    )
    let transport = ErasureGoldenTransport()
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "erasure-golden",
        transportEnvConfig: config,
        encodingConfig: encoding.config,
        suppressMissingPathHashesWarning: true
    )
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)
    #expect(await adapter.usesSyncTablesForTesting())
    #expect(await adapter.usesPerPlayerTablesForTesting())

    func join(_ n: Int) async throws {
        let session = SessionID("s\(n)"), client = ClientID("c\(n)")
        await adapter.onConnect(sessionID: session, clientID: client)
        try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: session, clientID: client, playerID: PlayerID("p\(n)"), waitsByEvent: true)
        await keeper.waitForInFlightWorkForTesting()
    }
    func tick() async {
        await keeper.stepTickOnce()
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
    }

    // A join's first sync is the view at the last published sync (the seed's observed tick),
    // so p1's comes before any tick, and p2's, after one, carries the board and the ticks.
    try await join(1)
    await tick()
    try await join(2)
    await tick()
    // p3's seat was published by the first tick: its first sync carries `/scores`.
    try await join(3)
    await tick()
    await adapter.onDisconnect(sessionID: SessionID("s2"), clientID: ClientID("c2"))
    await keeper.waitForInFlightWorkForTesting()
    await tick()

    var lines: [String] = []
    let sent = await transport.sent
    for target in Set(sent.map(\.target)).sorted() {
        let frames = sent.filter { $0.target == target }.map(\.data)
        lines.append("\(target) first \(frames[0].base64EncodedString())")
        lines.append("\(target) frames " + frames.map { String(DeterministicHash.fnv1a64($0), radix: 16) }.joined(separator: " "))
    }

    await keeper.waitForRecorderSubmissionsForTesting()
    let recorder = try #require(await keeper.getReevaluationRecorder())
    for entry in ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames()) {
        switch entry {
        case .output(let o):
            let perPlayer = (o.perPlayerHashes ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            lines.append("output \(o.streamIndex) \(o.turnKind) tick=\(o.observedTickId.map(String.init) ?? "-") b=\(o.broadcastHash.map(String.init) ?? "-") pp=\(o.perPlayerHash.map(String.init) ?? "-") [\(perPlayer)] ev=\(o.eventsHash.map(String.init) ?? "-")")
        case .marker(let m):
            lines.append("marker \(m.streamIndex) \(m.kind) \(m.playerID ?? "-") rejoin=\(m.rejoin) view=\(m.viewHash.map(String.init) ?? "-")")
        }
    }
    return lines.joined(separator: "\n")
}

/// The summaries recorded at main (f889bea4), before the erasure (the third join added in
/// Review's round on #1221, recorded at main as well). A frame hash is FNV-1a 64 of
/// its bytes; a stream hash is the recorded canonical hash.
private let erasureGoldens: [InTurnEncoding: String] = [
    .json: """
    session(s1) first eyJwYXRjaGVzIjpbeyJvcCI6InJlcGxhY2UiLCJwYXRoIjoiXC9ib2FyZCIsInZhbHVlIjp7fX0seyJvcCI6InJlcGxhY2UiLCJwYXRoIjoiXC90aWNrcyIsInZhbHVlIjowfV0sInR5cGUiOiJmaXJzdFN5bmMifQ==
    session(s1) frames fb0232cb00c175e a4be83c1758e48ae 7e3863cd470a614e 85da07dc30f2bd09 a2134b848c017b43 3e10c38094efa1c8 e5b837e21c755097 6d60fb4ecf97104b fc1ac2a842b6c7c7
    session(s2) first eyJwYXRjaGVzIjpbeyJvcCI6InJlcGxhY2UiLCJwYXRoIjoiXC9ib2FyZCIsInZhbHVlIjp7InQxIjoxMH19LHsib3AiOiJyZXBsYWNlIiwicGF0aCI6IlwvdGlja3MiLCJ2YWx1ZSI6MX1dLCJ0eXBlIjoiZmlyc3RTeW5jIn0=
    session(s2) frames b850fad775d7d3ff 85da07dc30f2bd09 467d166a2d43cc4c 3e10c38094efa1c8 a84ff1c676a7f2b8
    session(s3) first eyJwYXRjaGVzIjpbeyJvcCI6InJlcGxhY2UiLCJwYXRoIjoiXC9ib2FyZCIsInZhbHVlIjp7InQyIjoyMH19LHsib3AiOiJyZXBsYWNlIiwicGF0aCI6Ilwvc2NvcmVzIiwidmFsdWUiOnsicDMiOjEwOH19LHsib3AiOiJyZXBsYWNlIiwicGF0aCI6IlwvdGlja3MiLCJ2YWx1ZSI6Mn1dLCJ0eXBlIjoiZmlyc3RTeW5jIn0=
    session(s3) frames 164e495c9d022e7 3e10c38094efa1c8 69b6730c30b45118 6d60fb4ecf97104b a46512ae7802248b
    marker 0 seed p1 rejoin=false view=11745387599983309741
    output 1 tick tick=0 b=6067600221051977385 pp=10178290116380971827 [] ev=-
    marker 2 seed p2 rejoin=false view=7040779061175708990
    output 3 tick tick=1 b=6714640560502661672 pp=13718974757809302471 [] ev=-
    marker 4 seed p3 rejoin=false view=4720440625853238327
    output 5 tick tick=2 b=15278617989882485065 pp=5224409839948429317 [] ev=-
    marker 6 clear p2 rejoin=false view=-
    output 7 tick tick=3 b=12920855434423160498 pp=801365513948124308 [] ev=-
    """,
    .opcodeJsonArray: """
    session(s1) first WzEsWyJcL2JvYXJkIiwxLHt9XSxbIlwvdGlja3MiLDEsMF1d
    session(s1) frames 297e79cd9063e52 a4be83c1758e48ae a36e228133028c19 85da07dc30f2bd09 b04849cdd0ffc3d2 3e10c38094efa1c8 8cbd7dcabdf28b1c 6d60fb4ecf97104b 285cb1b0192f954c
    session(s2) first WzEsWyJcL2JvYXJkIiwxLHsidDEiOjEwfV0sWyJcL3RpY2tzIiwxLDFdXQ==
    session(s2) frames 7ef5a19f86bea617 85da07dc30f2bd09 12de130692662411 3e10c38094efa1c8 586eedf74e6bd331
    session(s3) first WzEsWyJcL2JvYXJkIiwxLHsidDIiOjIwfV0sWyJcL3Njb3JlcyIsMSx7InAzIjoxMDh9XSxbIlwvdGlja3MiLDEsMl1d
    session(s3) frames 15a0c0278a2bdda7 3e10c38094efa1c8 ffecd3acb539205d 6d60fb4ecf97104b b8faa29b5931e7dc
    marker 0 seed p1 rejoin=false view=11745387599983309741
    output 1 tick tick=0 b=6067600221051977385 pp=10178290116380971827 [] ev=-
    marker 2 seed p2 rejoin=false view=7040779061175708990
    output 3 tick tick=1 b=6714640560502661672 pp=13718974757809302471 [] ev=-
    marker 4 seed p3 rejoin=false view=4720440625853238327
    output 5 tick tick=2 b=15278617989882485065 pp=5224409839948429317 [] ev=-
    marker 6 clear p2 rejoin=false view=-
    output 7 tick tick=3 b=12920855434423160498 pp=801365513948124308 [] ev=-
    """,
    .messagepack: """
    session(s1) first kwGTpi9ib2FyZAGAk6YvdGlja3MBAA==
    session(s1) frames f3ca66da8b473e3b dac159f1c28989d8 4e606249fa814e24 d7523d4facfc256e 477c58fc74ec056d 9fa5c35b90197598 477c55fc74ec0054 c7e91e3246b1e332 477c51fc74ebf988
    session(s2) first kwGTpi9ib2FyZAGBonQxCpOmL3RpY2tzAQE=
    session(s2) frames 8bf1e8814fac73a d7523d4facfc256e 4e5d0149fa7e737a 9fa5c35b90197598 6171ecfc839e1e39
    session(s3) first lAGTpi9ib2FyZAGBonQyFJOnL3Njb3JlcwGBonAzbJOmL3RpY2tzAQI=
    session(s3) frames bd141995e12da492 9fa5c35b90197598 58cf44fc7ebbf1c5 c7e91e3246b1e332 58cf5cfc7ebc1a8d
    marker 0 seed p1 rejoin=false view=11745387599983309741
    output 1 tick tick=0 b=6067600221051977385 pp=11258208009451592157 [] ev=3812113697992478541
    marker 2 seed p2 rejoin=false view=7040779061175708990
    output 3 tick tick=1 b=6714640560502661672 pp=13269042966120755690 [] ev=8395083349718530928
    marker 4 seed p3 rejoin=false view=4720440625853238327
    output 5 tick tick=2 b=15278617989882485065 pp=1940437057035092832 [] ev=180819243611982435
    marker 6 clear p2 rejoin=false view=-
    output 7 tick tick=3 b=12920855434423160498 pp=8196213078657227087 [] ev=10048879229861660146
    """,
]

@Suite("Adapter erasure golden: the frames and sync stream of a scripted land (#1097 step 8)", .timeLimit(.minutes(1)))
struct AdapterErasureGoldenTests {
    @Test("A scripted land's frames and sync stream match the golden", arguments: InTurnEncoding.allCases)
    func matchesTheGolden(encoding: InTurnEncoding) async throws {
        let summary = try await erasureGoldenSummary(encoding)
        #expect(summary == erasureGoldens[encoding], "\(encoding): the summary changed; it is now:\n\(summary)")
    }

    @Test("The script gives the same summary twice", arguments: InTurnEncoding.allCases)
    func isDeterministic(encoding: InTurnEncoding) async throws {
        let first = try await erasureGoldenSummary(encoding)
        let second = try await erasureGoldenSummary(encoding)
        #expect(first == second)
    }
}
