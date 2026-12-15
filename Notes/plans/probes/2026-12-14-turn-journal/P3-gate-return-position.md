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
