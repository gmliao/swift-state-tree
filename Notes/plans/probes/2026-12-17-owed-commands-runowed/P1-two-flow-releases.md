# P1 — one release, N resumes: owed order against commit order

A throwaway test, appended to `Tests/SwiftStateTurnsTests/FlowStepLinkTests.swift` (it uses that file's private `ended`, `call` and `answer` helpers), run on main at the header's commit with `swift test --filter ProbeTwoReleases`, three runs.

Two or three instances of one step flow park on barrier key `"k"` (`.wait("k")`). One `.release("k")` input (`flowRelease`) frees them all. Each resumed round appends `start * 100 + flows.owed.count` to `committed` and exits owing `"owe <start>"`. The owed count a round reads is the committed list's length when the round runs. 0, 1, 2 means each resume runs in its own step after the previous resume committed; 0, 0, 0 would mean one step.

Answer:
- The owed list is in commit order every time.
- The resumes run oldest caller first.
- Each resume is its own later step: the release's step owes nothing, and N resumes take N steps.

Source:

```swift
// PROBE ONLY (B3-1c / 0a: two flow releases in one step; never pushed).
@Suite("PROBE b31c two releases", .serialized, .timeLimit(.minutes(1)))
struct ProbeTwoReleases {
    /// Two instances parked on "k"; one release takes both. Each resumed round owes; each
    /// round notes how much of the owed list was committed when it ran (0 for both = one step).
    @Test("two flow releases in one step: owed order against commit order", arguments: [[1, 2], [2, 1], [3, 1, 2]])
    func twoReleases(_ order: [Int]) async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Wait2", call: Int.self)
            .step("wait", yields: Int.self) { model, _, step, wake, _ in
                let start = step.call as! Int
                let kind = wake.kind
                _ = consume wake
                if kind == .first { return .wait("k") }
                model.committed.append(start * 100 + model.flows.owed.count)
                return .exit(.done(start), owes: ["owe \(start)"])
            })], fixture: fixture)
        var calls: [Task<Int, any Error>] = []
        for (n, value) in order.enumerated() {
            calls.append(call(actor, value))
            guard await fixture.reach("barrier wait #\(n + 1)") else { Issue.record("no wait \(n + 1)"); return }
        }
        await actor.send(.release("k"))
        var answers: [String] = []
        for task in calls { answers.append(await answer(task)) }
        let owed = await actor.read { $0.flows.owed }
        let committed = await actor.read { $0.committed }
        print("PROBE-REL order=\(order) answers=\(answers) committed=\(committed) owed=\(owed)")
        let commitOrder = committed.map { "owe \($0 / 100)" }
        #expect(owed == commitOrder, "owed \(owed) vs commit order \(commitOrder)")
        #expect(committed.allSatisfy { $0 % 100 == 0 } || committed.map { $0 % 100 } == Array(0..<committed.count), "\(committed)")
    }
}
```
