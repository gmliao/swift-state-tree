# P6: a throwaway Swift Testing file, run once and not committed

Copied into `Tests/SwiftStateTurnsTests/F6dTimerProbe2Tests.swift`, run with `swift test --filter F6dTimerProbe2Tests`, then removed. Same fixture as P1–P2 (`DeadlineActor`): the test clock moves only by `release(through:)`.

```swift
import Testing
@testable import SwiftStateTurns

/// F6d probe P6 (throwaway; Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/).
struct F6dTimerProbe2Tests {
    /// P6 (Review S1 on #1440): a timer armed at an instant already past fires at the next wake,
    /// with no clock advance, at the clock's current instant.
    @Test("P6: an arm at a past instant fires without the clock moving")
    func p6() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.arm(1, seconds: 6))
        actor.clock.release(through: 6)
        await fixture.reach("timer wake #1")
        print("P6 after 6: \(await actor.log)")
        // The clock stays at 6; key 2 is armed at 5, already past.
        await actor.send(.arm(2, seconds: 5))
        await fixture.reach("timer wake #2")
        print("P6 past arm: \(await actor.log)")
        // And one armed from a fire's own step, at an instant already past (the end step's re-arm).
        await actor.send(.onTickArm(3, labels: [4], seconds: [4]))
        await actor.send(.arm(3, seconds: 5))
        await fixture.reach("timer wake #3")
        await fixture.reach("timer wake #4")
        print("P6 re-arm from a fire: \(await actor.log)")
    }
}
```
