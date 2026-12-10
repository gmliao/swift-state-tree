// Tests/SwiftStateTreeTests/KeeperFlowFrameTests.swift
//
// #954 plan §7.5 (the maintainer's F), Review r0 on #1260: the keeper's `withFlowFrame`, run by
// a live keeper's core. No production land declares a flow until the join's (5b-2), so these
// cases give a keeper test definitions (`init(flowTesting:)`) and begin them through
// `KeeperInput.flowForTesting`, which takes the same frame path as the three wake entries.
//
// What reverting `withFlowFrame`'s parts turns red:
// - appending the staging on a settle too, or never: the commit and settle cases;
// - leaving the lent flag set: `KeeperTestPort.flowFrameLent` after the run;
// - losing the side's write between entries: the timer entry's read of it.

import Foundation
import SwiftStateTurns
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct KeeperFlowFrameTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var unused: Int = 0
}

/// What the test flows' bodies and staged actions saw, in order. A test waits for an entry
/// (`waitFor`): resumed by the note that adds it, not by polling.
private final class FlowFrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var waiters: [(String, CheckedContinuation<Void, Never>)] = []

    func note(_ entry: String) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            entries.append(entry)
            let ready = waiters.filter { $0.0 == entry }.map(\.1)
            waiters.removeAll { $0.0 == entry }
            return ready
        }
        for waiter in ready { waiter.resume() }
    }

    var all: [String] { lock.withLock { entries } }

    /// Returns once `entry` is in the log. The suite's time limit bounds a run that never adds it.
    func waitFor(_ entry: String) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if entries.contains(entry) { return true }
                waiters.append((entry, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

private enum FlowFrameTestError: Error, Equatable { case ended }

/// The input-turn flows' answer: a plain value naming its `KeeperReply` (no production flow
/// answers this type).
@PlainData
private struct FlowFrameTestAnswer: KeeperFlowAnswer {
    let count: Int
    var keeperReply: KeeperReply { .count(count) }
}

/// A key no production step releases: no player has this ID.
private let parkKey = KeeperBarrierKey.leaveEnd(PlayerID("keeper-flow-frame-test"), generation: Epoch(rawValue: 0))
/// The side's value the result entry writes and the timer entry reads.
private let sideMark = 4242

private let mailboxFailure = LandFailure(kind: .syncPlan, detail: "keeper-flow-frame-test mailbox", position: LandFailurePosition(stage: .syncPhase))

private func definition(_ name: String, _ links: [FlowLink<KeeperModel>], hasCaller: Bool = false, repliesThroughHost: Bool = false) -> FlowDefinition<KeeperModel> {
    FlowDefinition(
        name: name, links: links, hasCaller: hasCaller, commitLink: links.count - 1, repliesThroughHost: repliesThroughHost,
        onDrain: { _, _ in .failed(CancellationError()) },
        onSuperseded: { _, _ in .failed(CancellationError()) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) }
    )
}

/// Definition 0 runs one link in each wake entry: the result (`flowResult`), then the timer
/// (`flowTimer`), then the resume (`flowResume`). Definition 1 stages an action and fails the
/// land in the same entry, so the final check fails and the entry settles. Definition 2 is its
/// control: the same staging, committed.
private func makeDefinitions(_ log: FlowFrameLog) -> [FlowDefinition<KeeperModel>] {
    let work: FlowLink<KeeperModel> = .prepare(
        "work", deadline: nil, runsIn: .completion,
        prepare: { _, _, value in value },
        run: { ask, _ in ask },
        decision: FlowDecision(
            validate: { _, _, value in .accept(value) },
            apply: { m, frame, value, _ in
                log.note("result entry, lent \(m.flowFrameLent)")
                frame.side.serverInputMaxInFlight = sideMark
                frame.outputs.stage { log.note("staged by the result entry") }
                return value
            }
        )
    )
    let pause: FlowLink<KeeperModel> = .after("pause", delay: .milliseconds(1))
    let park: FlowLink<KeeperModel> = .gate("park", maxRuns: 2) { _, frame, value, wake in
        switch wake {
        case .first:
            log.note("timer entry, side \(frame.side.serverInputMaxInFlight)")
            return .wait(parkKey, timeout: nil)
        case .released:
            log.note("resume entry")
            return .open(value)
        case .result, .timer:
            log.note("unexpected wake")
            return .open(value)
        }
    }
    let stage: FlowLink<KeeperModel> = .apply("stage") { _, frame, value in
        frame.outputs.stage { log.note("staged by the resume entry") }
        return value
    }
    // The commit link refuses: a keeper flow's `.done` value is a `KeeperReply`, which no test
    // value is, and a refusal still commits the step (the apply before it stays).
    let finish: FlowLink<KeeperModel> = .validate(
        "finish", supersedes: nil, acquires: nil,
        decision: FlowDecision(validate: { _, _, _ in .refuse(FlowFrameTestError.ended) }, apply: { _, _, value, _ in value })
    )
    let failing: FlowLink<KeeperModel> = .apply("fail") { _, frame, value in
        frame.outputs.stage { log.note("staged by the settled entry") }
        _ = frame.side.sharedDrainFlag.setFailed(
            LandFailure(kind: .syncPlan, detail: "keeper-flow-frame-test", position: LandFailurePosition(stage: .syncPhase))
        )
        return value
    }
    let commits: FlowLink<KeeperModel> = .apply("commit") { _, frame, value in
        frame.outputs.stage { log.note("staged by the committed entry") }
        return value
    }
    // 5b-2a: links whose request's result is taken by the land's input turn (`.inputTurn`),
    // inside `applyInputs`, in that batch's frame.
    // Its request notes that it ran, so a test knows the begin arrived without awaiting the caller.
    let inTurnNoted: FlowLink<KeeperModel> = .prepare(
        "in-turn-noted", deadline: nil, runsIn: .inputTurn,
        prepare: { _, _, value in value },
        run: { ask, _ in
            log.note("request ran")
            return ask
        },
        decision: FlowDecision(
            validate: { _, _, value in .accept(value) },
            apply: { m, frame, value, _ in
                log.note("input turn, lent \(m.flowFrameLent)")
                frame.outputs.stage { log.note("staged by the input turn") }
                return FlowFrameTestAnswer(count: value as! Int)
            }
        )
    )
    let inTurnFails: FlowLink<KeeperModel> = .prepare(
        "in-turn-fails", deadline: nil, runsIn: .inputTurn,
        prepare: { _, _, value in value },
        run: { ask, _ in ask },
        decision: FlowDecision(
            validate: { _, _, value in .accept(value) },
            apply: { _, frame, value, _ in
                frame.outputs.stage { log.note("staged by the settled input turn") }
                // The mailbox's failure: the final check fails, and the batch's step settles.
                frame.side.sharedTransportFailure.note(mailboxFailure)
                log.note("input turn posted the failure")
                return value
            }
        )
    )
    return [
        definition("wakes", [work, pause, park, stage, finish], hasCaller: true),
        definition("settles", [failing]),
        definition("commits", [commits]),
        definition("in-turn", [inTurnNoted], hasCaller: true, repliesThroughHost: true),
        definition("in-turn-settles", [inTurnFails], hasCaller: true, repliesThroughHost: true),
    ]
}

private func makeKeeper(_ log: FlowFrameLog, ticks: Bool = false) -> LandKeeper<KeeperFlowFrameTestState> {
    let land = ticks
        ? Land("keeper-flow-frame-test", using: KeeperFlowFrameTestState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {}
        }
        : Land("keeper-flow-frame-test", using: KeeperFlowFrameTestState.self) { Rules {} }
    return LandKeeper(
        flowTesting: land,
        initialState: KeeperFlowFrameTestState(),
        flowDefinitions: makeDefinitions(log)
    )
}

@Suite("Keeper flow frame (#954 F)", .timeLimit(.minutes(1)))
struct KeeperFlowFrameTests {
    @Test("Each wake entry runs its link in the frame once; a commit keeps its staging, the side's write carries over, and the lent flag is cleared")
    func wakeEntriesRunInTheFrame() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        let call = Task { try await keeper.testPort.calledFlow(definition: 0, value: 7) }
        await log.waitFor("timer entry, side \(sideMark)")
        #expect(await keeper.testPort.flowFrameLent() == false)
        await keeper.testPort.flow(.releaseAll)
        await log.waitFor("staged by the resume entry")
        #expect(log.all == [
            "result entry, lent true",
            "staged by the result entry",
            "timer entry, side \(sideMark)",
            "resume entry",
            "staged by the resume entry",
        ])
        #expect(await keeper.testPort.flowFrameLent() == false)
        // The commit link's refusal is the flow's answer to its caller.
        await #expect(throws: FlowFrameTestError.ended) { _ = try await call.value }
    }

    @Test("A settled entry drops the flow's staging; a committed one runs it")
    func settleDropsTheStaging() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        // Each begin steps before the send returns, and a kept staging runs at that step's flush.
        await keeper.testPort.flow(.begin(definition: 2, value: 7))
        #expect(log.all == ["staged by the committed entry"])
        await keeper.testPort.flow(.begin(definition: 1, value: 7))
        #expect(log.all == ["staged by the committed entry"], "the settled entry's staging ran")
        #expect(await keeper.testPort.flowFrameLent() == false)
    }

    // MARK: - 5b-2a: a flow item in the land's input turn (#954 plan §7.5)

    @Test("A flow item's input turn runs in the batch's frame, commits its staging, and the tickless drain answers its handoff (16a, 16b)")
    func inputTurnRunsInTheBatchFrame() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        // The request's result is appended as a pending item, which the tickless land's input
        // drain applies; the commit's `.done` is handed to the host and answered at the batch end.
        let call = Task { try await keeper.testPort.calledFlow(definition: 3, value: 5) }
        await log.waitFor("request ran")
        // Settled: the drain ran. A driver that discarded the handoff leaves the caller waiting.
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0, "the drain's batch didn't answer the flow's caller")
        #expect(log.all == ["request ran", "input turn, lent true", "staged by the input turn"])
        #expect(await keeper.testPort.flowFrameLent() == false)
        guard waiting == 0 else { return }
        let reply = try await call.value
        guard case .count(let value) = reply else {
            Issue.record("expected the flow's answer, got \(reply)")
            return
        }
        #expect(value == 5)
    }

    @Test("A flow item whose step settles ends the batch, drops its staging, and fails the land with the mailbox's cause (cases 1, 16a)")
    func settledInputTurnEndsTheBatch() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        // The settle drops the handoff; the instance waits for the land's end, whose walk
        // answers it: one answer, an error.
        let call = Task { try await keeper.testPort.calledFlow(definition: 4, value: 5) }
        await log.waitFor("input turn posted the failure")
        // The end walk answers the caller once the land's teardown ends the core.
        await keeper.waitForDrainTaskForTesting()
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0, "the land's end didn't answer the settled flow's caller")
        #expect(log.all == ["input turn posted the failure"], "the settled step's staging ran")
        if waiting == 0 { await #expect(throws: (any Error).self) { _ = try await call.value } }
        #expect(await keeper.testPort.landFailure() == mailboxFailure)
        #expect(await keeper.testPort.flowFrameLent() == false)
    }

    @Test("On a tick land the flow item waits for the tick, whose batch runs it and answers its handoff (16a, the tick driver)")
    func tickLandRunsTheInputTurnInItsTick() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log, ticks: true)
        let call = Task { try await keeper.testPort.calledFlow(definition: 3, value: 9) }
        await log.waitFor("request ran")
        // Loops are off: no tick ran, so the item still waits (a tick land schedules no drain),
        // and its caller with it.
        #expect(await keeper.testPort.flowCallersWaiting() == 1)
        #expect(log.all == ["request ran"], "the input turn ran before the tick")
        await keeper.stepTickOnce()
        // A tick driver that discarded the handoff leaves the caller waiting.
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0, "the tick's batch didn't answer the flow's caller")
        guard waiting == 0 else { return }
        let reply = try await call.value
        guard case .count(let value) = reply else {
            Issue.record("expected the flow's answer, got \(reply)")
            return
        }
        #expect(value == 9)
        #expect(log.all == ["request ran", "input turn, lent true", "staged by the input turn"])
    }
}
