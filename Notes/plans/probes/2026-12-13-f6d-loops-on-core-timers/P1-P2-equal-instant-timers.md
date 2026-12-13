# P1, P2: a throwaway Swift Testing file, run once and not committed

Copied into `Tests/SwiftStateTurnsTests/F6dTimerProbeTests.swift`, run with `swift test --filter F6dTimerProbeTests`, then removed. It uses the existing `DeadlineActor`/`DeadlineMachine` fixture (`Tests/SwiftStateTurnsTests/Support/DeadlineMachine.swift`): `.arm(key, seconds:)` arms key's timer in its own step, `.onTickArm(label, labels:, seconds:)` makes label's fire re-arm the listed keys, and a fire logs `tick <key> at <seconds>`.

```swift
import Testing
@testable import SwiftStateTurns

/// F6d probes (throwaway; Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/).
struct F6dTimerProbeTests {
    /// P1: two keys' timers due at one instant step in arm order, and a later re-arm of the same
    /// instant moves its key behind the other: the order follows the latest arms.
    @Test("P1: equal-instant timers of two keys fire in the order of their latest arms")
    func p1() async {
        for (name, arms) in [("4 then 3", [4, 3]), ("3 then 4", [3, 4]), ("4, 3, then 4 again", [4, 3, 4])] {
            let fixture = Fixture()
            let actor = DeadlineActor(fixture: fixture)
            for key in arms { await actor.send(.arm(key, seconds: 6)) }
            actor.clock.release(through: 6)
            await fixture.reach("timer wake #1")
            print("P1 \(name): \(await actor.log)")
        }
    }

    /// P2: a step that re-arms another key's timer, in the same wake where that timer was due,
    /// drops the due fire: the replaced timer fires at its new instant only.
    @Test("P2: a timer replaced by a step of the same wake doesn't fire at its old instant")
    func p2() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.onTickArm(4, labels: [3], seconds: [7]))
        await actor.send(.arm(4, seconds: 6))
        await actor.send(.arm(3, seconds: 6))
        actor.clock.release(through: 6)
        await fixture.reach("timer wake #1")
        print("P2 after 6: \(await actor.log)")
        actor.clock.release(through: 7)
        await fixture.reach("timer wake #2")
        print("P2 after 7: \(await actor.log)")
    }
}
```
