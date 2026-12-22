// The join attempt's lifecycle on `JoinAttemptEnd` (#546 B3-3d PR 1c; plan
// `Notes/plans/2026-12-13-b3-3d-one-join-chain.md`, "One lifecycle the budget reads"): one
// synchronized stage, `ledgerRead → keeperStarted → admitted → outcomeReceived → answerConsumed`,
// with a terminal `timedOut` reachable only from `ledgerRead`, beside the `ended` flag; and the
// budget's expiry as one locked decision that reads the stage and sets `ended` itself.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

/// Drives a fresh attempt along `path` (each step must be legal), and returns it.
private func attempt(at path: [JoinAttemptStage]) -> JoinAttemptEnd {
    let end = JoinAttemptEnd()
    for stage in path { precondition(end.advance(to: stage), "illegal step to \(stage) on \(path)") }
    return end
}

/// The path from `ledgerRead` to each stage, through legal transitions.
private let pathTo: [JoinAttemptStage: [JoinAttemptStage]] = [
    .ledgerRead: [],
    .keeperStarted: [.keeperStarted],
    .admitted: [.keeperStarted, .admitted],
    .outcomeReceived: [.keeperStarted, .admitted, .outcomeReceived],
    .answerConsumed: [.keeperStarted, .admitted, .outcomeReceived, .answerConsumed],
    .timedOut: [.timedOut],
]

/// The plan's legal transitions, and nothing else.
private let legal: Set<[JoinAttemptStage]> = [
    [.ledgerRead, .keeperStarted], [.ledgerRead, .timedOut], [.ledgerRead, .answerConsumed],
    [.keeperStarted, .admitted], [.keeperStarted, .outcomeReceived],
    [.admitted, .outcomeReceived],
    [.outcomeReceived, .answerConsumed],
    [.timedOut, .answerConsumed],
]

private let allStages: [JoinAttemptStage] = [.ledgerRead, .keeperStarted, .admitted, .outcomeReceived, .answerConsumed, .timedOut]

@Suite("The join attempt's lifecycle (#546 B3-3d 1c)")
struct JoinAttemptLifecycleTests {
    @Test("a new attempt is at ledgerRead, not ended")
    func newAttemptIsMapping() {
        let end = JoinAttemptEnd()
        #expect(end.stage == .ledgerRead)
        #expect(!end.isEnded)
    }

    /// Every (from, to) pair: `advance` moves exactly on the plan's legal transitions, and a
    /// refused move leaves the stage where it was.
    @Test("advance moves on the legal transitions only", arguments: allStages, allStages)
    func legalTransitionsOnly(from: JoinAttemptStage, to: JoinAttemptStage) throws {
        let end = attempt(at: try #require(pathTo[from]))
        let moved = end.advance(to: to)
        #expect(moved == legal.contains([from, to]), "\(from) → \(to)")
        #expect(end.stage == (moved ? to : from))
    }

    /// `ended` is a separate flag: once set, `advance` refuses `keeperStarted` and `admitted`,
    /// so a join the budget or another ender ended is never started or admitted after it. The
    /// other moves still apply (an outcome still arrives, an answer is still consumed).
    @Test("once ended, advance refuses keeperStarted and admitted, and allows the rest", arguments: allStages, allStages)
    func endedRefusesStartAndAdmission(from: JoinAttemptStage, to: JoinAttemptStage) throws {
        let end = attempt(at: try #require(pathTo[from]))
        end.markEnded()
        let moved = end.advance(to: to)
        let expected = legal.contains([from, to]) && to != .keeperStarted && to != .admitted
        #expect(moved == expected, "ended, \(from) → \(to)")
    }

    /// The expiry's decision table (rev 14): one locked read of the stage that sets `ended`
    /// itself.
    @Test("expire at ledgerRead times out: the stage is timedOut and the attempt ended")
    func expireAtMapping() {
        let end = JoinAttemptEnd()
        #expect(end.expire() == .timedOut)
        #expect(end.stage == .timedOut && end.isEnded)
        #expect(!end.advance(to: .keeperStarted), "a timed-out attempt never starts its keeper join")
    }

    @Test("expire at keeperStarted voids: the attempt ended, the void mail to post")
    func expireAtKeeperStarted() {
        let end = attempt(at: [.keeperStarted])
        #expect(end.expire() == .voided)
        #expect(end.stage == .keeperStarted && end.isEnded)
        #expect(!end.advance(to: .admitted), "a voided attempt is never admitted")
        #expect(end.advance(to: .outcomeReceived), "its outcome still arrives")
    }

    @Test("expire at admitted or later leaves the join to its handler and marks nothing", arguments: [JoinAttemptStage.admitted, .outcomeReceived, .answerConsumed])
    func expireAfterAdmission(stage: JoinAttemptStage) throws {
        let end = attempt(at: try #require(pathTo[stage]))
        #expect(end.expire() == .leftToHandler(ensureWake: false))
        #expect(end.stage == stage && !end.isEnded)
    }

    /// Another ender set `ended` first (rev 14, Codex should 2): the expiry decides nothing,
    /// but at `keeperStarted` it ensures the wake (the void's coalescing setter).
    @Test("expire after another ender: left to that ender, the wake ensured only at keeperStarted", arguments: [JoinAttemptStage.ledgerRead, .keeperStarted, .admitted, .outcomeReceived])
    func expireAfterAnotherEnder(stage: JoinAttemptStage) throws {
        let end = attempt(at: try #require(pathTo[stage]))
        end.markEnded()
        #expect(end.expire() == .leftToHandler(ensureWake: stage == .keeperStarted))
        #expect(end.stage == stage, "the stage doesn't move")
    }

    @Test("a second expire decides nothing more")
    func expireTwice() {
        let end = JoinAttemptEnd()
        #expect(end.expire() == .timedOut)
        #expect(end.expire() == .leftToHandler(ensureWake: false))
        let started = attempt(at: [.keeperStarted])
        #expect(started.expire() == .voided)
        #expect(started.expire() == .leftToHandler(ensureWake: true))
    }

    /// The linearization point (rev 13): the outcome's publication and the expiry both take the
    /// one lock. Publication first: the expiry reads `outcomeReceived` and does nothing. Expiry
    /// first: it voids, and the outcome published after is still received.
    @Test("the outcome's publication and the expiry linearize on the lock, in both orders", arguments: [true, false])
    func outcomeAndExpiryLinearize(outcomeFirst: Bool) {
        let end = attempt(at: [.keeperStarted])
        if outcomeFirst {
            #expect(end.advance(to: .outcomeReceived))
            #expect(end.expire() == .leftToHandler(ensureWake: false))
            #expect(!end.isEnded)
        } else {
            #expect(end.expire() == .voided)
            #expect(end.advance(to: .outcomeReceived))
            #expect(end.isEnded)
        }
    }
}

extension TransportAdapter {
    /// Tests: the lifecycle stage of the session's join attempt, while its record exists.
    func joinAttemptStage(_ sessionID: SessionID) -> JoinAttemptStage? {
        joinAttempt(of: sessionID)?.attemptEnd?.stage
    }

    /// Tests: whether the session's join attempt is marked ended, while its record exists.
    func isJoinAttemptEnded(_ sessionID: SessionID) -> Bool {
        joinAttempt(of: sessionID)?.attemptEnd?.isEnded ?? false
    }
}
