# P9-continuation-position (#1568 rev 0.4, Codex M6)

A throwaway opt-in Swift Testing suite on branch `probe-archive/1568-m6-m7` (pushed as `probe/1568-m6-m7`, renamed so the commit stays reachable) (`Tests/SwiftStateTurnsTests/JournalSchedulerReviewTests.swift`, verbatim below), run once on the dev Mac and not merged. An `.afterBatch` follow-up steps in the continuation job (`TurnActor.swift:225–232, 805–840, 1034–1043`), a job the scheduler owns. Held at its start (`onContinuationHoldForTesting`, `:226`), the same inputs are run with `.end(1)` before or after the job: the follow-up runs in one order and is abandoned in the other. So the continuation job's position is injected, as M5's gate return is.

Run after `swift build --build-tests` at the branch's head:

    JOURNAL_REVIEW=1 swift test --skip-build --filter JournalSchedulerReviewTests

```swift
import Foundation
@testable import SwiftStateTurns
import Testing

// Throwaway probes for #1568 rev 0.4 (Codex M6, M7), opt-in. Each runs the same inputs in two
// orders of one scheduler-owned or upstream event, and compares the outcome.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["JOURNAL_REVIEW"] == "1"))
struct JournalSchedulerReviewTests {
    /// M6: an `.afterBatch` follow-up (the default `.arm` trigger) steps in the continuation job.
    /// The job held at its start; `.end(1)` sent before or after the job runs.
    static func continuation(jobFirst: Bool) async -> (ran: Int, log: [String]) {
        let f = Fixture()
        let a = FollowUpActor(fixture: f)
        await a.holdContinuationsForJournalProbe()
        await a.send(.script([.start(1), .arm("A")]))
        _ = await f.reach("continuation #1")
        if jobFirst {
            f.open("continuation go")
            _ = await bounded { await a.waitForQuiescence() }
            await a.send(.script([.end(1)]))
        } else {
            await a.send(.script([.end(1)]))
            f.open("continuation go")
        }
        _ = await bounded { await a.waitForQuiescence() }
        let s = await a.snapshot()
        return (s.ran, s.log)
    }

    @Test func continuationPosition() async {
        let early = await Self.continuation(jobFirst: true)
        let late = await Self.continuation(jobFirst: false)
        print("M6 early:", early.ran, early.log)
        print("M6 late: ", late.ran, late.log)
        #expect(early.ran == late.ran, "(early → \(early.ran)) == (late → \(late.ran))")
    }

    /// M7: an input parked behind a held key, with a withdraw token; the token withdrawn while
    /// it is parked, or not. The admitted input is the same value both times. `.tokened` replies
    /// to no caller, so it is sent, not awaited: whether it stepped is read from the log
    /// ("parked P"). The hold's gate is opened at the end so the core reaches quiescence.
    static func parked(withdrawWhileParked: Bool) async -> (outcome: String, log: [String]) {
        let f = Fixture()
        let a = MailboxActor(fixture: f, maxReleasesPerBatch: 64, mailboxCapacity: 8)
        await a.send(.script([.start(1), .hold(gate: "h", key: 1)]))
        let token = WithdrawToken()
        await a.send(.tokened("P", token))
        _ = await f.reach("park #1")
        if withdrawWhileParked { token.withdraw() }
        await a.send(.script([.end(1)]))
        f.open("h")
        _ = await bounded { await a.waitForQuiescence() }
        let log = await a.log
        return (log.contains("parked P") ? "stepped" : "not stepped", log)
    }

    @Test func withdrawWhileParked() async {
        let kept = await Self.parked(withdrawWhileParked: false)
        let withdrawn = await Self.parked(withdrawWhileParked: true)
        print("M7 kept:     ", kept.outcome, kept.log)
        print("M7 withdrawn:", withdrawn.outcome, withdrawn.log)
        #expect(kept.outcome == withdrawn.outcome, "(kept → \(kept.outcome)) == (withdrawn → \(withdrawn.outcome))")
    }
}

#if DEBUG
extension FollowUpActor {
    /// Holds every continuation job at its start: each opens "continuation #n", then waits for
    /// "continuation go" (as `CountActor.holdContinuations`).
    func holdContinuationsForJournalProbe() {
        let fixture = self.fixture
        core.hooks.onContinuationHoldForTesting = {
            fixture.openCounted("continuation")
            return { await fixture.wait("continuation go") }
        }
    }
}
#endif
```
