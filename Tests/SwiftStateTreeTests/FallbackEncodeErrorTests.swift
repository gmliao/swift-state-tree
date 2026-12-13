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
    /// Runs at each encode, after the note: a row posts a failure from inside the drain's
    /// fallback encode, between the drain's pick of its batch and the batch's step (#1425).
    let onEncode: @Sendable (Int) -> Void
    init(onEncode: @escaping @Sendable (Int) -> Void = { _ in }) { self.onEncode = onEncode }
    func note(_ n: Int) {
        lock.withLock { encoded.append(n) }
        onEncode(n)
    }
    var encodes: [Int] { lock.withLock { encoded } }

    /// The probe of the row that encodes, bound for the row's task and the tasks it starts: the
    /// keeper's drain runs the encode in a job the row's call started, so it inherits the value,
    /// and parallel rows each see their own probe (#1105, from #1104).
    @TaskLocal static var current: FallbackEncodeProbe?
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
private func unrecordedAction(sequence: Int64, n: Int) -> KeeperPendingItem {
    .action(KeeperPendingActionItem(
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

@Suite("A fallback record encode's error stays with its input (#1090)", .serialized, .timeLimit(.minutes(2)))
struct FallbackEncodeErrorTests {
    /// Finding 1 (#1425): the drain picked its batch before the step whose prologue failed the land.
    @Test("a batch picked before the step's prologue failed the land is not applied, and its callers are answered")
    func droppedBatchCannotApplyAfterPrologue() async throws {
        let source = LandKeeper( // keeper-entry: allow the row drives the source keeper's core twin through KeeperCoreHarness (#1425)
            definition: fallbackEncodeLand(), initialState: FallbackEncodeState(),
            enableLiveStateHashRecording: true, autoStartLoops: false,
            landID: "review-stale-batch:\(UUID().uuidString)"
        )
        await source.awaitInitialization()
        await source.appendPendingItemForTesting(unrecordedAction(sequence: 1_000_001, n: 9))
        let harness = KeeperCoreHarness(await source.coreTwinForTesting())
        await harness.start()
        let probe = FallbackEncodeProbe { _ in
            _ = harness.post(.landFailure(LandFailure(
                kind: .syncPlan, detail: "after selecting batch", position: LandFailurePosition(stage: .syncPhase)
            )))
        }
        try await FallbackEncodeProbe.$current.withValue(probe) {

            await harness.drive(.tickDue())
            await harness.waitForSubmissions()
            let read = await harness.differentialRead()
            #expect(read.failure?.detail == "after selecting batch")
            #expect((read.model.state as! FallbackEncodeState).applied.isEmpty)
            let frames = await (try #require(await source.getReevaluationRecorder())).getAllFrames()
            #expect(frames.flatMap { $0.actions.map(\.sequence) }.isEmpty)
        }
    }

    /// Finding 1's callers: the batch's items stayed queued through the pick (the body removes
    /// them, `removingFromQueue:`), so the failure's `dropPendingInputs` answers each caller.
    @Test("the callers of a batch picked before the step's prologue failed the land get landClosed, and none hangs")
    func droppedBatchAnswersItsCallers() async throws {
        let source = LandKeeper( // keeper-entry: allow the row drives the source keeper's core twin through KeeperCoreHarness (#1425)
            definition: fallbackEncodeLand(), initialState: FallbackEncodeState(),
            enableLiveStateHashRecording: true, autoStartLoops: false,
            landID: "review-stale-batch-callers:\(UUID().uuidString)"
        )
        await source.awaitInitialization()
        await source.appendPendingItemForTesting(unrecordedAction(sequence: 1_000_001, n: 9))
        let harness = KeeperCoreHarness(await source.coreTwinForTesting())
        await harness.start()
        // Only the queued item's fallback encode posts: the caller's action is encoded at intake.
        let probe = FallbackEncodeProbe { n in
            guard n == 9 else { return }
            _ = harness.post(.landFailure(LandFailure(
                kind: .syncPlan, detail: "after selecting batch", position: LandFailurePosition(stage: .syncPhase)
            )))
        }
        try await FallbackEncodeProbe.$current.withValue(probe) {

            let envelope = ActionEnvelope(
                typeIdentifier: String(describing: FallbackEncodeAction.self), payload: AnyCodable(FallbackEncodeAction(n: 5)))
            let who = KeeperCaller(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"), ticket: .unfenced)
            let call = Task { try await harness.call(.action(envelope, who)) }
            let reply = await resultWithinHangBound(call)
            guard case let .success(.action(.failure(error)))? = reply else {
                Issue.record("the caller's reply: \(String(describing: reply))")
                return
            }
            #expect(error as? LandInputRejection == .landClosed, "\(error)")
            let read = await harness.differentialRead()
            #expect(read.failure?.detail == "after selecting batch")
            #expect((read.model.state as! FallbackEncodeState).applied.isEmpty, "no item of the batch applied")
        }
    }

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
        try await FallbackEncodeProbe.$current.withValue(probe) {

            // A tickless tick: its drain takes both inputs.
            await harness.drive(.tickDue())
            await harness.waitForSubmissions()

            #expect(probe.encodes == [-1, 9], "each encode runs once: \(probe.encodes)")
            let read = await harness.differentialRead()
            #expect((read.model.state as! FallbackEncodeState).applied == [9], "only the input whose encode threw is refused")
            #expect(read.failure == nil)
            let frames = await (try #require(await source.getReevaluationRecorder())).getAllFrames()
            #expect(frames.flatMap { $0.actions.map(\.sequence) } == [1_000_001], "the refused input threw before its record")
        }
    }
}
