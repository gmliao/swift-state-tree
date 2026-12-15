# P3: a follow-up gate's return position is an injected observation (#1568 rev 0.3, M5)

A throwaway Swift Testing suite, `Tests/SwiftStateTurnsTests/JournalGateReviewTests.swift`,
opt-in through `JOURNAL_REVIEW=1`, run once and removed (not committed). It uses the existing
`FollowUpActor` and `Fixture` test support.

`run(gateFirst:)`: start key 1, arm follow-up A behind gate "a" (`.arm("A", .work(gate: "a",
result: false))`), then the gate's return and `.end(1)` in the given order. `gateReturnPosition`
compares the two orders and expects the same number of follow-ups run:

    #expect(early.ran == late.ran, "(early → \(early.ran)) == (late → \(late.ran))")

Red, as M5 predicted: the inputs are the same; only the gate's return position differs, and the
follow-up runs in one order (its arm still waiting when the gate returns, `TurnActor.swift:897-906`)
and is abandoned in the other (the key ended first). Run after `swift build --build-tests` on
#1568's head:

    JOURNAL_REVIEW=1 swift test --skip-build --filter JournalGateReviewTests

## The test, verbatim (rev 0.4, Review nit)

The gate return position is the only variable: both runs send the same two scripts; `gateFirst`
only moves `f.open("gate a")` before or after `.end(1)`.

```swift
import Foundation
@testable import SwiftStateTurns
import Testing

// Throwaway probe for #1568 rev 0.3 (M5), opt-in: the same inputs, with only the follow-up
// gate's return placed before or after the key's end, give different follow-up outcomes. So the
// gate's return position is an injected observation; whether the follow-up runs is its consequence.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["JOURNAL_REVIEW"] == "1"))
struct JournalGateReviewTests {
    /// Runs: start key 1, arm follow-up A behind gate "a"; then the gate's return and `.end(1)`
    /// in the given order. Returns how many follow-ups ran, and the log.
    static func run(gateFirst: Bool) async -> (ran: Int, log: [String]) {
        let f = Fixture()
        let a = FollowUpActor(fixture: f)
        await a.send(.script([.start(1), .arm("A", .work(gate: "a", result: false))]))
        _ = await f.reach("at gate a")
        if gateFirst {
            f.open("gate a")
            _ = await bounded { await a.waitForQuiescence() }
            await a.send(.script([.end(1)]))
        } else {
            await a.send(.script([.end(1)]))
            f.open("gate a")
        }
        _ = await bounded { await a.waitForQuiescence() }
        let s = await a.snapshot()
        return (s.ran, s.log)
    }

    @Test func gateReturnPosition() async {
        let early = await Self.run(gateFirst: true)
        let late = await Self.run(gateFirst: false)
        print("early:", early.ran, early.log)
        print("late: ", late.ran, late.log)
        #expect(early.ran == late.ran, "(early → \(early.ran)) == (late → \(late.ran))")
    }
}
```
