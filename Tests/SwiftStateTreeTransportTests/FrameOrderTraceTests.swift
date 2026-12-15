// Tests/SwiftStateTreeTransportTests/FrameOrderTraceTests.swift
//
// The cross-process determinism trace (#854) for the adapter's frames (#1580). The state trace
// (DeterminismTraceTests) drives a bare keeper and sees no frames; this one runs a land behind a
// TransportAdapter whose transport records every frame it is handed. Per checkpoint (after each
// join, each tick and a leave) it records the order in which the adapter handed frames to the
// transport (the targets, in send order) and, per recipient, a digest of that recipient's frames.
// The CI step "Determinism trace across processes" writes the trace in one process and compares
// it in another, whose hash seed differs: a recipient order that follows the hash seed (#1105,
// the dictionary walk that #1581 sorted) diverges there. Both suites are skipped unless
// SST_DETERMINISM_TRACE_DIR is set.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct FrameOrderTraceState: StateNodeProtocol {
    @Sync(.broadcast) var ticks: Int = 0
    @Sync(.broadcast) var board: [String: Int] = [:]
    @Sync(.perPlayerSlice()) var scores: [PlayerID: Int] = [:]
    init() {}
}

@Payload
struct FrameOrderTraceNotice: ServerEventPayload {
    let tick: Int
    init(tick: Int) { self.tick = tick }
}

private func makeFrameOrderTraceLand() -> LandDefinition<FrameOrderTraceState> {
    Land("frame-order-trace", using: FrameOrderTraceState.self) {
        AccessControl { UnverifiedTakeover() }
        ServerEvents { Register(FrameOrderTraceNotice.self) }
        Rules {
            OnJoin { state, ctx in state.scores[ctx.playerID] = 1 }
            OnLeave { state, ctx in state.scores.removeValue(forKey: ctx.playerID) }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                state.board["t\(state.ticks)"] = state.ticks
                for (index, player) in state.scores.keys.sorted(by: { $0.rawValue < $1.rawValue }).enumerated() {
                    state.scores[player, default: 0] += index + 1
                }
                ctx.emitEvent(FrameOrderTraceNotice(tick: state.ticks), to: .all)
                ctx.requestSyncNow()
            }
        }
    }
}

private actor FrameOrderRecordingTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var sent: [(target: String, data: Data)] = []
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) { sent.append(("\(target)", message)) }
    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates { sent.append(("\(target)", data)) }
    }
    func take() -> [(target: String, data: Data)] { defer { sent = [] }; return sent }
}

/// One checkpoint: the targets in send order, and per target the FNV-1a 64 of its frames' bytes
/// in its own order.
private struct FrameOrderCheckpoint: Codable, Equatable {
    var label: String
    var order: [String]
    var digests: [String: String]
}

private struct FrameOrderTrace: Codable, Equatable {
    var format = 1
    var checkpoints: [FrameOrderCheckpoint]
}

private func frameOrderTrace(players: Int = 8) async throws -> FrameOrderTrace {
    // Sync tables (broadcast and per player) and typed leaf values on, so the sync phase walks
    // the recipients the way the default path does.
    var config = AdapterTestHarness<FrameOrderTraceState>.pinnedEnvConfig()
    config.perPlayerSyncTables = true
    let transport = FrameOrderRecordingTransport()
    let harness = try await AdapterTestHarness(
        makeFrameOrderTraceLand(), initialState: FrameOrderTraceState(), transport: transport,
        landID: "frame-order-trace", transportEnvConfig: config,
        adapterOptions: AdapterTestOptions(encodingConfig: InTurnEncoding.messagepack.config, suppressMissingPathHashesWarning: true)
    )
    let adapter = harness.adapter

    var checkpoints: [FrameOrderCheckpoint] = []
    func checkpoint(_ label: String) async {
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
        let frames = await transport.take()
        var perTarget: [String: [Data]] = [:]
        for frame in frames { perTarget[frame.target, default: []].append(frame.data) }
        let digests = perTarget.mapValues { list in
            String(DeterministicHash.fnv1a64(list.reduce(into: Data()) { $0.append($1) }), radix: 16)
        }
        checkpoints.append(FrameOrderCheckpoint(label: label, order: frames.map(\.target), digests: digests))
    }
    func join(_ n: Int) async throws {
        let joined = try await harness.join("p\(n)", session: "s\(n)", client: "c\(n)")
        try #require(joined != nil, "p\(n)'s join wasn't answered")
        await checkpoint("join p\(n)")
    }
    func tick(_ n: Int) async throws {
        try await harness.land.advance(ticks: 1)
        await checkpoint("tick \(n)")
    }

    for n in 1...players { try await join(n) }
    for n in 1...4 { try await tick(n) }
    await adapter.onDisconnect(sessionID: SessionID("s3"), clientID: ClientID("c3"))
    _ = await harness.land.settle()
    await checkpoint("leave p3")
    for n in 5...6 { try await tick(n) }
    try await harness.land.finish()
    return FrameOrderTrace(checkpoints: checkpoints)
}

private let environment = ProcessInfo.processInfo.environment

/// The trace file in the directory the CI step names; unset, both suites are skipped.
private let frameOrderTraceFile = environment["SST_DETERMINISM_TRACE_DIR"]
    .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).appendingPathComponent("frame-order.json") }

/// Each process must have its own hash seed: a fixed seed would hide the dependency this traces.
private func requireRandomHashSeed() throws {
    try #require(environment["SWIFT_DETERMINISTIC_HASHING"] == nil,
                 "SWIFT_DETERMINISTIC_HASHING is set: it would hide a hash-order dependency")
}

private var updatesTrace: Bool { environment["SST_DETERMINISM_TRACE_UPDATE"] == "1" }

/// The CI step's first process: with `SST_DETERMINISM_TRACE_UPDATE=1`, it writes the trace.
@Suite("FrameOrderTraceWriteTests", .timeLimit(.minutes(2)), .enabled(if: frameOrderTraceFile != nil))
struct FrameOrderTraceWriteTests {
    @Test("Writes the adapter's frame-order trace")
    func write() async throws {
        try requireRandomHashSeed()
        try #require(updatesTrace, "the write runs with SST_DETERMINISM_TRACE_UPDATE=1")
        let url = try #require(frameOrderTraceFile)
        let trace = try await frameOrderTrace()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(trace).write(to: url)
        print("FRAME-ORDER wrote \(trace.checkpoints.count) checkpoints, \(trace.checkpoints.map(\.order.count).reduce(0, +)) frames")
    }
}

/// The CI step's second process: without the update variable, it compares against the first
/// process's trace. Its hash seed differs, so a hash-ordered recipient list diverges here.
@Suite("FrameOrderTraceCompareTests", .timeLimit(.minutes(2)), .enabled(if: frameOrderTraceFile != nil))
struct FrameOrderTraceCompareTests {
    @Test("The adapter's frame order and per-recipient digests match the previous process's trace")
    func compare() async throws {
        try requireRandomHashSeed()
        try #require(!updatesTrace, "the compare runs without SST_DETERMINISM_TRACE_UPDATE")
        let url = try #require(frameOrderTraceFile)
        let data = try #require(try? Data(contentsOf: url), "no trace at \(url.path): the write step didn't run")
        let expected = try JSONDecoder().decode(FrameOrderTrace.self, from: data)
        let found = try await frameOrderTrace()
        #expect(expected.checkpoints.count == found.checkpoints.count)
        for (e, f) in zip(expected.checkpoints, found.checkpoints) where e != f {
            let order = e.order == f.order ? "order equal" : "order \(e.order) vs \(f.order)"
            let digests = e.digests == f.digests ? "digests equal" : "digests differ for \(e.digests.keys.filter { e.digests[$0] != f.digests[$0] }.sorted())"
            Issue.record("FRAME-ORDER diverged at \(e.label): \(order); \(digests)")
            return
        }
        print("FRAME-ORDER matched \(found.checkpoints.count) checkpoints")
    }
}
