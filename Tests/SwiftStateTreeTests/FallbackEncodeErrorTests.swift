// Tests/SwiftStateTreeTests/FallbackEncodeErrorTests.swift
//
// An input queued before the land recorded holds no record bytes, so the input drain encodes its
// fallback record bytes with the payload's own `encode(to:)` before the batch's frame. Each
// prepared encode keeps its own error: the input whose encode threw is refused alone, and its
// bytes aren't encoded again (#1090: the actor's `runInputTurnForTesting` case, on the core twin).

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct FallbackEncodeState: StateNodeProtocol {
    @Sync(.broadcast)
    var applied: [Int] = []

    public init() {}
}

@Payload
struct FallbackEncodeAck: ResponsePayload {
    let n: Int
}

/// Counts each encode of a `FallbackEncodeAction`, by its `n`, in order.
final class FallbackEncodeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var encoded: [Int] = []
    func note(_ n: Int) { lock.withLock { encoded.append(n) } }
    var encodes: [Int] { lock.withLock { encoded } }

    /// Process-wide: only this `.serialized` suite may use `FallbackEncodeAction`.
    nonisolated(unsafe) static var current: FallbackEncodeProbe?
}

/// An action whose `encode(to:)` throws for a negative `n`.
@Payload
struct FallbackEncodeAction: ActionPayload {
    typealias Response = FallbackEncodeAck
    let n: Int

    func encode(to encoder: Encoder) throws {
        FallbackEncodeProbe.current?.note(n)
        if n < 0 { throw FallbackEncodeError() }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(n, forKey: .n)
    }

    private enum CodingKeys: String, CodingKey { case n }
}

struct FallbackEncodeError: Error {}

private func fallbackEncodeLand() -> LandDefinition<FallbackEncodeState> {
    Land("fallback-encode", using: FallbackEncodeState.self) {
        Rules {
            HandleAction(FallbackEncodeAction.self) { state, action, _ in
                state.applied.append(action.n)
                return FallbackEncodeAck(n: action.n)
            }
        }
    }
}

/// A queued action that holds no record bytes, as one queued before the land recorded.
private func unrecordedAction(sequence: Int64, n: Int) -> LandKeeper<FallbackEncodeState>.PendingItem {
    .action(LandKeeper<FallbackEncodeState>.PendingActionItem(
        sequence: sequence,
        decoded: .value(FallbackEncodeAction(n: n)),
        handlerIndex: nil,
        recorded: nil,
        playerID: PlayerID("p1"),
        clientID: ClientID("c1"),
        sessionID: SessionID("s1"),
        heldResolverOutputs: [:],
        // A tickless land drains the items resolved before its next tick id (0).
        resolvedAtTick: -1
    ))
}

@Suite("A fallback record encode's error stays with its input (#1090)", .serialized, .timeLimit(.minutes(1)))
struct FallbackEncodeErrorTests {
    @Test("A payload whose encode throws refuses only its own input, and is encoded once")
    func fallbackEncodeErrorStaysWithItsInput() async throws {
        let source = LandKeeper<FallbackEncodeState>(
            definition: fallbackEncodeLand(),
            initialState: FallbackEncodeState(),
            enableLiveStateHashRecording: true,
            autoStartLoops: false,
            landID: "fallback-encode:\(UUID().uuidString)"
        )
        await source.awaitInitialization()
        await source.appendPendingItemForTesting(unrecordedAction(sequence: 1_000_000, n: -1))
        await source.appendPendingItemForTesting(unrecordedAction(sequence: 1_000_001, n: 9))
        let harness = KeeperCoreHarness(await source.coreTwinForTesting())
        await harness.start()
        let probe = FallbackEncodeProbe()
        FallbackEncodeProbe.current = probe
        defer { FallbackEncodeProbe.current = nil }

        // A tickless tick: its drain takes both inputs.
        await harness.drive(.tickDue(fold: nil, foldStart: nil))
        await harness.waitForSubmissions()

        #expect(probe.encodes == [-1, 9], "each encode runs once: \(probe.encodes)")
        let read = await harness.differentialRead()
        #expect(read.model.state.applied == [9], "only the input whose encode threw is refused")
        #expect(read.failure == nil)
        let frames = await (try #require(await source.getReevaluationRecorder())).getAllFrames()
        #expect(frames.flatMap { $0.actions.map(\.sequence) } == [1_000_001], "the refused input threw before its record")
    }
}
