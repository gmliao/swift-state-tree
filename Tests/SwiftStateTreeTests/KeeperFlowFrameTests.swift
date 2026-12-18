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
import SwiftStateTreeTestSupport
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
    private var waiters: [(String, Int, CheckedContinuation<Void, Never>)] = []

    func note(_ entry: String) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            entries.append(entry)
            let seen = entries.filter { $0 == entry }.count
            let ready = waiters.filter { $0.0 == entry && seen >= $0.1 }.map(\.2)
            waiters.removeAll { $0.0 == entry && seen >= $0.1 }
            return ready
        }
        for waiter in ready { waiter.resume() }
    }

    var all: [String] { lock.withLock { entries } }

    /// Returns once `entry` is in the log `count` times. The suite's time limit bounds a run that
    /// never adds it.
    func waitFor(_ entry: String, count: Int = 1) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if entries.filter({ $0 == entry }).count >= count { return true }
                waiters.append((entry, count, continuation))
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

/// A key no production step releases for a flow: the end-of-step release frees only a flow's
/// `.leaveEnd` waits (a leave end with no leave in flight is freed at once), so the park waits
/// until the test's `.releaseAll` (#954 5c).
private let parkKey = KeeperBarrierKey.drainEnded
/// The side's value the result entry writes and the timer entry reads.
private let sideMark = 4242

private let mailboxFailure = LandFailure(kind: .syncPlan, detail: "keeper-flow-frame-test mailbox", position: LandFailurePosition(stage: .syncPhase))

/// The keeper's re-entry sentinel, set once the keeper exists: a link stores a refusal in it, as
/// a re-entry outside `callOut` in the same step would.
private final class SentinelBox: @unchecked Sendable {
    var sentinel: KeeperReentrySentinel?
    /// Holds definition 6's request until the test opens it (Review r2 on #1263).
    let requestGate = TestGate()
}

private func definition(
    _ name: String, _ links: [FlowLink<KeeperModel>], hasCaller: Bool = false, repliesThroughHost: Bool = false,
    onDrainLog: FlowFrameLog? = nil
) -> FlowDefinition<KeeperModel> {
    FlowDefinition(
        name: name, links: links, hasCaller: hasCaller, commitLink: links.count - 1, repliesThroughHost: repliesThroughHost,
        onDrain: { _, _ in
            onDrainLog?.note("onDrain ran")
            return .failed(CancellationError())
        },
        onSuperseded: { _, _ in .failed(CancellationError()) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) }
    )
}

/// Definition 0 runs one link in each wake entry: the result (`flowResult`), then the timer
/// (`flowTimer`), then the resume (`flowResume`). Definition 1 stages an action and fails the
/// land in the same entry, so the final check fails and the entry settles. Definition 2 is its
/// control: the same staging, committed.
private func makeDefinitions(_ log: FlowFrameLog, _ box: SentinelBox) -> [FlowDefinition<KeeperModel>] {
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
        return FlowApplied(value)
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
        // This entry settles: its staging is dropped and `failLand` is skipped, so nothing else
        // ends the failing segment (#1453).
        frame.side.sharedDrainFlag.endFailureSegment()
        return FlowApplied(value)
    }
    let commits: FlowLink<KeeperModel> = .apply("commit") { _, frame, value in
        frame.outputs.stage { log.note("staged by the committed entry") }
        return FlowApplied(value)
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
        run: { ask, _ in
            log.note("failing request ran")
            return ask
        },
        decision: FlowDecision(
            validate: { _, _, value in .accept(value) },
            apply: { _, frame, value, _ in
                frame.outputs.stage { log.note("staged by the settled input turn") }
                // The mailbox's failure: the final check fails, and the batch's step settles.
                frame.side.sharedNotedFailure.note(mailboxFailure)
                log.note("input turn posted the failure")
                return value
            }
        )
    )
    // A refusal stored in the step after the flow commits: the turn ends the land after the
    // batch (Review r1 on #1263, MF2).
    let inTurnReenters: FlowLink<KeeperModel> = .prepare(
        "in-turn-reenters", deadline: nil, runsIn: .inputTurn,
        prepare: { _, _, value in value },
        run: { ask, _ in
            log.note("reentering request ran")
            return ask
        },
        decision: FlowDecision(
            validate: { _, _, value in .accept(value) },
            apply: { _, _, value, _ in
                _ = box.sentinel?.noteRefusal(through: "keeper-flow-frame-test")
                log.note("input turn stored a refusal")
                return FlowFrameTestAnswer(count: value as! Int)
            }
        )
    )
    // A request whose result the test holds back, so it arrives after the land failed.
    let heldResult: FlowLink<KeeperModel> = .prepare(
        "held-result", deadline: nil, runsIn: .completion,
        prepare: { _, _, value in value },
        run: { ask, _ in
            log.note("held request ran")
            await box.requestGate.arrive()
            return ask
        },
        decision: FlowDecision(
            validate: { _, _, value in
                log.note("held result validated")
                return .accept(value)
            },
            apply: { _, _, value, _ in value }
        )
    )
    return [
        definition("wakes", [work, pause, park, stage, finish], hasCaller: true, onDrainLog: log),
        definition("settles", [failing]),
        definition("commits", [commits]),
        definition("in-turn", [inTurnNoted], hasCaller: true, repliesThroughHost: true),
        definition("in-turn-settles", [inTurnFails], hasCaller: true, repliesThroughHost: true),
        definition("in-turn-reenters", [inTurnReenters], hasCaller: true, repliesThroughHost: true),
        definition("held-result", [heldResult, pause], hasCaller: true, onDrainLog: log),
    ]
}

private func makeKeeper(_ log: FlowFrameLog, ticks: Bool = false, box: SentinelBox = SentinelBox()) -> LandKeeper<KeeperFlowFrameTestState> {
    let land = ticks
        ? Land("keeper-flow-frame-test", using: KeeperFlowFrameTestState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {}
        }
        : Land("keeper-flow-frame-test", using: KeeperFlowFrameTestState.self) { Rules {} }
    let keeper = LandKeeper(
        flowTesting: land,
        initialState: KeeperFlowFrameTestState(),
        flowDefinitions: makeDefinitions(log, box)
    )
    box.sentinel = keeper.behavior.reentrySentinel
    return keeper
}

// Two minutes: the called-begin row waits within the hang bound (60 s), and its named issue must
// come before the suite's limit (Main on #1430).
@Suite("Keeper flow frame (#954 F)", .timeLimit(.minutes(2)))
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

    /// #1425 (Codex r3 on #1430): a called begin whose frame's prologue fails the land begins no
    /// instance and answers its caller `landClosed` in that step.
    @Test("A called flow begin whose frame's prologue failed the land answers landClosed and begins no instance")
    func calledBeginOnAFailedPrologue() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        await keeper.awaitInitialization()
        await keeper.setInTurnProbeForTesting { [weak keeper] label in
            if label == "flow-for-testing", keeper?.failure == nil {
                keeper?.notePendingFailure(LandFailure(kind: .syncPlan, detail: "at the flow's begin", position: LandFailurePosition(stage: .syncPhase)))
            }
        }
        // Bounded: a begin that never answers its caller fails here by name, not by a hang.
        let call = Task { try await keeper.testPort.calledFlow(definition: 0, value: 7) }
        guard let outcome = await resultWithinHangBound(call) else {
            Issue.record("the called begin on a failed prologue never answered its caller")
            call.cancel()
            return
        }
        await keeper.setInTurnProbeForTesting(nil)
        #expect(keeper.failure?.detail == "at the flow's begin")
        guard case let .failure(error) = outcome else {
            Issue.record("the begin answered \(outcome)")
            return
        }
        // Exactly `landClosed`: a begun instance would answer its caller through its exit
        // (`landFailed`). The exit log isn't read: the failure's own teardown flow exits there,
        // by timing.
        #expect(error as? LandInputRejection == .landClosed, "\(error)")
        #expect(log.all.isEmpty, "no link of the called flow ran: \(log.all)")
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

    @Test("A flow item whose step settles ends the batch, drops its staging, and fails the land with the mailbox's cause; the end answers its caller (cases 1, 16a)")
    func settledInputTurnEndsTheBatch() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        // The settle drops the handoff; the land's end answers the caller, after the failure
        // teardown, which the hold keeps back (Review r1 on #1263, MF4).
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        let call = Task { try await keeper.testPort.calledFlow(definition: 4, value: 5) }
        await log.waitFor("input turn posted the failure")
        guard await teardown.waitForArrivals(1) else { Issue.record("the teardown never reached its hold"); return }
        #expect(await keeper.testPort.flowCallersWaiting() == 1, "the settled step answered its caller before the end")
        #expect(log.all == ["failing request ran", "input turn posted the failure"], "the settled step's staging ran")
        #expect(await keeper.testPort.landFailure() == mailboxFailure)
        teardown.open()
        await keeper.waitUntilDrained()
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0, "the land's end didn't answer the settled flow's caller")
        #expect(await keeper.testPort.flowFrameLent() == false)
        guard waiting == 0 else { return }
        await #expect(throws: FlowError.landFailed("\(mailboxFailure)", at: FlowPlace(link: 0, phase: .running))) { _ = try await call.value }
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

    // MARK: - Review r1 on #1263

    // On a tickless land the drain's body applies the stored refusal itself; on a tick land with
    // no transport the frame's backstop applies it after the body, so the answer reads the
    // sentinel.
    @Test("A turn that stores a refusal after a flow item committed answers the flow's caller landClosed, as its other callers (MF2)",
          arguments: [false, true])
    func reentryAfterFlowCommitClosesHeldReply(ticks: Bool) async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log, ticks: ticks)
        let probes = ProbeLog()
        await keeper.setInTurnProbeForTesting { probes.add($0) }
        let call = Task { try await keeper.testPort.calledFlow(definition: 5, value: 5) }
        await log.waitFor("reentering request ran")
        if ticks {
            #expect(await keeper.testPort.flowCallersWaiting() == 1)
            await keeper.stepTickOnce()
        }
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0, "the drain's batch didn't answer the flow's caller")
        #expect(log.all == ["reentering request ran", "input turn stored a refusal"])
        #expect(keeper.failure?.kind == .keeperReentry)
        #expect(probes.count(prefix: "flow-reply ") == 1)
        guard waiting == 0 else { return }
        await #expect(throws: LandInputRejection.landClosed) { _ = try await call.value }
        await keeper.waitUntilDrained()
    }

    @Test("A tick batch of a committed flow item, a settled one and one behind it: one landClosed send for the first, the end answers the rest (S)")
    func mixedBatchAnswersEachCallerOnce() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log, ticks: true)
        let probes = ProbeLog()
        await keeper.setInTurnProbeForTesting { probes.add($0) }
        // Each result is appended before the next begins, so the batch's order is fixed.
        let first = Task { try await keeper.testPort.calledFlow(definition: 3, value: 1) }
        await log.waitFor("request ran")
        #expect(await keeper.testPort.flowCallersWaiting() == 1)
        let settles = Task { try await keeper.testPort.calledFlow(definition: 4, value: 2) }
        await log.waitFor("failing request ran")
        #expect(await keeper.testPort.flowCallersWaiting() == 2)
        let behind = Task { try await keeper.testPort.calledFlow(definition: 3, value: 3) }
        await log.waitFor("request ran", count: 2)
        #expect(await keeper.testPort.flowCallersWaiting() == 3)
        await keeper.stepTickOnce()
        await keeper.waitUntilDrained()
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0)
        // The item behind the settled one never ran; only the first was answered through the
        // batch's send, once.
        #expect(log.all.filter { $0.hasPrefix("input turn, lent") } == ["input turn, lent true"])
        #expect(probes.count(prefix: "flow-reply ") == 1)
        guard waiting == 0 else { return }
        await #expect(throws: LandInputRejection.landClosed) { _ = try await first.value }
        await #expect(throws: FlowError.landFailed("\(mailboxFailure)", at: FlowPlace(link: 0, phase: .running))) { _ = try await settles.value }
        await #expect(throws: FlowError.landFailed("\(mailboxFailure)", at: FlowPlace(link: 0, phase: .pendingInputTurn))) { _ = try await behind.value }
    }

    @Test("A forced shutdown of a tick land drops a pending flow item in the engine's step before the destroy handlers (MF1)")
    func drainDropsPendingFlowBeforeDestroy() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log, ticks: true)
        let call = Task { try await keeper.testPort.calledFlow(definition: 3, value: 4) }
        await log.waitFor("request ran")
        #expect(await keeper.testPort.flowCallersWaiting() == 1)
        // No tick runs: the item is still pending when the drain drops its inputs.
        await keeper.forceShutdown()
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0)
        #expect(log.all == ["request ran"], "the dropped item ran")
        guard waiting == 0 else { return }
        await #expect(throws: FlowError.landClosed(at: FlowPlace(link: 0, phase: .pendingInputTurn))) { _ = try await call.value }
    }

    @Test("A keeper that failed outside a flow entry ends its parked flow with the failed-land exit and the first cause; no onDrain runs (MF3)")
    func failedKeeperEndSkipsOnDrainAndKeepsFirstCause() async throws {
        let log = FlowFrameLog()
        let keeper = makeKeeper(log)
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        let call = Task { try await keeper.testPort.calledFlow(definition: 0, value: 7) }
        await log.waitFor("timer entry, side \(sideMark)")
        let first = LandFailure(kind: .syncPlan, detail: "keeper-flow-frame-test first", position: LandFailurePosition(stage: .syncPhase))
        let later = LandFailure(kind: .syncEncode, detail: "keeper-flow-frame-test later", position: LandFailurePosition(stage: .syncPhase))
        await keeper.failLandForTesting(first)
        guard await teardown.waitForArrivals(1) else { Issue.record("the teardown never reached its hold"); return }
        // A later failure in the mailbox: the drain flag's first cause stays the land's.
        await keeper.testPort.noteTransportFailure(later)
        teardown.open()
        await keeper.waitUntilDrained()
        let waiting = await keeper.testPort.flowCallersWaiting()
        #expect(waiting == 0)
        #expect(!log.all.contains("onDrain ran"), "the end ran onDrain on a failed land")
        guard waiting == 0 else { return }
        await #expect(throws: FlowError.landFailed("\(first)", at: FlowPlace(link: 2, phase: .wait))) { _ = try await call.value }
    }
}

extension KeeperFlowFrameTests {
    @Test("A flow result that arrives during a failed keeper's teardown takes the failed-land exit: no onDrain runs (Review r2, MF3)")
    func resultDuringFailedTeardownSkipsOnDrain() async throws {
        let log = FlowFrameLog()
        let box = SentinelBox()
        defer { box.requestGate.open() }
        let keeper = makeKeeper(log, box: box)
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        let call = Task { try await keeper.testPort.calledFlow(definition: 6, value: 7) }
        await log.waitFor("held request ran")
        let cause = LandFailure(kind: .syncPlan, detail: "keeper-flow-frame-test teardown", position: LandFailurePosition(stage: .syncPhase))
        await keeper.failLandForTesting(cause)
        guard await teardown.waitForArrivals(1) else { Issue.record("the teardown never reached its hold"); return }
        // The result steps while the teardown is held: no flow entry has read the failure yet.
        box.requestGate.open()
        // A failed land's instance is answered by the end's walk, not by this step.
        #expect(await keeper.testPort.flowCallersWaiting() == 1)
        #expect(!log.all.contains("onDrain ran"), "onDrain ran on the failed land")
        teardown.open()
        await keeper.waitUntilDrained()
        #expect(await keeper.testPort.flowCallersWaiting() == 0)
        #expect(!log.all.contains("onDrain ran"))
        await #expect(throws: FlowError.landFailed("\(cause)", at: FlowPlace(link: 0, phase: .running))) { _ = try await call.value }
    }
}

/// The keeper's in-turn probes, counted by prefix.
private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    func count(prefix: String) -> Int { lock.withLock { entries.filter { $0.hasPrefix(prefix) }.count } }
}
