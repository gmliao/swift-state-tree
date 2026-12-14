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
/// Review's round on #1221, recorded at main as well), then recorded again when the join flow
/// became the default (#954 5c, F1): each join now commits at a tick of its own, so every later
/// tick ID moves, and the script has one tick output per join more. Recorded again for the
/// in-turn join (#1333): each session's first frame is its JoinResponse; the stream records each
/// join's tick and its flip's sync-only turn; and in MessagePack the join tick's broadcast no
/// longer reaches the joiner (its firstSync is the cut): the tick 1 output's events hash covers
/// one event, and s1's first frame after its firstSync, which carried both notices
/// (payloads `tick: 1` and `tick: 2`), now carries only `tick: 2`. Every test tick's broadcast and per-player
/// hash, and every seed's view hash, is unchanged. A frame hash is FNV-1a 64 of its bytes; a
/// stream hash is the recorded canonical hash.
private let erasureGoldens: [InTurnEncoding: String] = [
    .json: """
    session(s1) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAxIiwicGxheWVyU2xvdCI6MTI1LCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s1) frames 3550b50d3f75182b a0f9f51ce1a40ce5 85da07dc30f2bd09 a2134b848c017b43 3e10c38094efa1c8 e5b837e21c755097 6d60fb4ecf97104b fc1ac2a842b6c7c7 62f2c3ce47f13662 8f6fff40485d3193 3a0fb1f161d4d24d aae947b520355a85 931b242610b1056c 34e5c6b1968906b7
    session(s2) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAyIiwicGxheWVyU2xvdCI6NDQ4LCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s2) frames d7db81b331390c78 dccf80064667512a 6d60fb4ecf97104b 5085ad3b37e61ec8 62f2c3ce47f13662 ed96f98bc8cc2d79 3a0fb1f161d4d24d b1fd7c856af510db
    session(s3) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAzIiwicGxheWVyU2xvdCI6MjAzLCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s3) frames b57da8a3928c664c 6d542833bac084f5 3a0fb1f161d4d24d 1bf3b819ba37bc5a 931b242610b1056c aedc16cd1453d1aa
    output 0 tick tick=0 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    output 1 syncOnly tick=0 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    marker 2 seed p1 rejoin=false view=6207491294624392621
    output 3 tick tick=1 b=6714640560502661672 pp=10399490964012439009 [] ev=-
    output 4 tick tick=2 b=15278617989882485065 pp=9878140197817277167 [] ev=-
    output 5 syncOnly tick=2 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    marker 6 seed p2 rejoin=false view=1277246104719059031
    output 7 tick tick=3 b=12920855434423160498 pp=464679474215127792 [] ev=-
    output 8 tick tick=4 b=8708153770112146311 pp=6118569347528272634 [] ev=-
    output 9 syncOnly tick=4 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    marker 10 seed p3 rejoin=false view=7164343699541886597
    output 11 tick tick=5 b=9000522155285719668 pp=10223700645667070295 [] ev=-
    marker 12 clear p2 rejoin=false view=-
    output 13 tick tick=6 b=14761023785395863317 pp=2267975565664074439 [] ev=-
    """,
    .opcodeJsonArray: """
    session(s1) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAxIiwicGxheWVyU2xvdCI6MTI1LCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s1) frames 3550b50d3f75182b 57d0c00b40243bfd 85da07dc30f2bd09 b04849cdd0ffc3d2 3e10c38094efa1c8 8cbd7dcabdf28b1c 6d60fb4ecf97104b 285cb1b0192f954c 62f2c3ce47f13662 4011b23b28b8f004 3a0fb1f161d4d24d c6a49b400b51fe52 931b242610b1056c 606c5588bc167010
    session(s2) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAyIiwicGxheWVyU2xvdCI6NDQ4LCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s2) frames d7db81b331390c78 f427a4c17278118a 6d60fb4ecf97104b 225f55329e3a899 62f2c3ce47f13662 329baf853fd34aee 3a0fb1f161d4d24d 7f593695913f9b50
    session(s3) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAzIiwicGxheWVyU2xvdCI6MjAzLCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s3) frames b57da8a3928c664c c4f2ddd8c710d78d 3a0fb1f161d4d24d b17a0791f92a3e03 931b242610b1056c 3d2bcc48e3e00e43
    output 0 tick tick=0 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    output 1 syncOnly tick=0 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    marker 2 seed p1 rejoin=false view=6207491294624392621
    output 3 tick tick=1 b=6714640560502661672 pp=10399490964012439009 [] ev=-
    output 4 tick tick=2 b=15278617989882485065 pp=9878140197817277167 [] ev=-
    output 5 syncOnly tick=2 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    marker 6 seed p2 rejoin=false view=1277246104719059031
    output 7 tick tick=3 b=12920855434423160498 pp=464679474215127792 [] ev=-
    output 8 tick tick=4 b=8708153770112146311 pp=6118569347528272634 [] ev=-
    output 9 syncOnly tick=4 b=12161962213042174405 pp=12161962213042174405 [] ev=-
    marker 10 seed p3 rejoin=false view=7164343699541886597
    output 11 tick tick=5 b=9000522155285719668 pp=10223700645667070295 [] ev=-
    marker 12 clear p2 rejoin=false view=-
    output 13 tick tick=6 b=14761023785395863317 pp=2267975565664074439 [] ev=-
    """,
    .messagepack: """
    session(s1) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAxIiwicGxheWVyU2xvdCI6MTI1LCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s1) frames 3550b50d3f75182b 5d8efa7f0585acd8 d7523d4facfc256e 477c58fc74ec056d 9fa5c35b90197598 477c55fc74ec0054 c7e91e3246b1e332 477c51fc74ebf988 c4da8092186c0ee4 477c3cfc74ebd5d9 11d6056e7d33f2be 477c46fc74ebe6d7 15af03d0dc23fd60 477c6ffc74ec2c82
    session(s2) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAyIiwicGxheWVyU2xvdCI6NDQ4LCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s2) frames d7db81b331390c78 b503a46f24a3d108 c7e91e3246b1e332 617208fc839e4dcd c4da8092186c0ee4 6171fafc839e3603 11d6056e7d33f2be 6171cefc839deb3f
    session(s3) first eyJraW5kIjoiam9pblJlc3BvbnNlIiwicGF5bG9hZCI6eyJqb2luUmVzcG9uc2UiOnsibGFuZElEIjoiZXJhc3VyZS1nb2xkZW4iLCJsYW5kSW5zdGFuY2VJZCI6ImVyYXN1cmUtZ29sZGVuIiwibGFuZFR5cGUiOiIiLCJwbGF5ZXJJRCI6InAzIiwicGxheWVyU2xvdCI6MjAzLCJyZXF1ZXN0SUQiOiJ0ZXN0LWpvaW4iLCJzdWNjZXNzIjp0cnVlfX19
    session(s3) frames b57da8a3928c664c 6877b7a19059bc6c 11d6056e7d33f2be 58cf2cfc7ebbc8fd 15af03d0dc23fd60 58cf3afc7ebbe0c7
    output 0 tick tick=0 b=12161962213042174405 pp=12161962213042174405 [] ev=3812113697992478541
    output 1 syncOnly tick=0 b=12161962213042174405 pp=12161962213042174405 [] ev=12161962213042174405
    marker 2 seed p1 rejoin=false view=6207491294624392621
    output 3 tick tick=1 b=6714640560502661672 pp=15416584634071741452 [] ev=11466907106019248095
    output 4 tick tick=2 b=15278617989882485065 pp=14727732021009985815 [] ev=9237333404715345576
    output 5 syncOnly tick=2 b=12161962213042174405 pp=12161962213042174405 [] ev=12161962213042174405
    marker 6 seed p2 rejoin=false view=1277246104719059031
    output 7 tick tick=3 b=12920855434423160498 pp=16438795650194952715 [] ev=2413134650579571844
    output 8 tick tick=4 b=8708153770112146311 pp=12952841869340779673 [] ev=12281194636829249555
    output 9 syncOnly tick=4 b=12161962213042174405 pp=12161962213042174405 [] ev=12161962213042174405
    marker 10 seed p3 rejoin=false view=7164343699541886597
    output 11 tick tick=5 b=9000522155285719668 pp=2537205782433943657 [] ev=960807339752702841
    marker 12 clear p2 rejoin=false view=-
    output 13 tick tick=6 b=14761023785395863317 pp=11395760379563136317 [] ev=7751768557941120978
    """,
]

@Suite("Adapter erasure golden: the frames and sync stream of a scripted land (#1097 step 8)", .joinBudgetOff, .timeLimit(.minutes(2)))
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
