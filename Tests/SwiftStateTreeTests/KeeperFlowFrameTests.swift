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

/// A key no production step releases: no player has this ID.
private let parkKey = KeeperBarrierKey.leaveEnd(PlayerID("keeper-flow-frame-test"), generation: Epoch(rawValue: 0))
/// The side's value the result entry writes and the timer entry reads.
private let sideMark = 4242

private func definition(_ name: String, _ links: [FlowLink<KeeperModel>], hasCaller: Bool = false) -> FlowDefinition<KeeperModel> {
    FlowDefinition(
        name: name, links: links, hasCaller: hasCaller, commitLink: links.count - 1,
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
    return [definition("wakes", [work, pause, park, stage, finish], hasCaller: true), definition("settles", [failing]), definition("commits", [commits])]
}

private func makeKeeper(_ log: FlowFrameLog) -> LandKeeper<KeeperFlowFrameTestState> {
    LandKeeper(
        flowTesting: Land("keeper-flow-frame-test", using: KeeperFlowFrameTestState.self) { Rules {} },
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
}
