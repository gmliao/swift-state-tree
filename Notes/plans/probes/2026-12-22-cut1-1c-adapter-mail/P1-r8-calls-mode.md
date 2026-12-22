# P1: r8's calls-mode side, a same-session direct rejoin inside a refused attempt's owed-leave window

A throwaway row appended to `Tests/SwiftStateTreeTransportTests/JoinEndChainTests.swift` (it uses that file's private `JoinEndChainFixture`), run with `swift test --filter ProbeR8CallsMode` on macOS, debug. Not committed. Its source:

```swift
// PROBE (not committed): a host's direct rejoin on the same session inside a refused
// attempt's owed-leave window. What does calls mode do: refuse, wait, or admit?
private final class ProbeFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
}
@Suite("PROBE r8 calls mode", .serialized, .timeLimit(.minutes(1)))
struct ProbeR8CallsMode {
    @Test("probe: same-session direct rejoin while the older attempt's owed leave is held")
    func sameSessionRejoinInsideTheOwedLeave() async throws {
        let f = await JoinEndChainFixture()
        let leave = TestGate()
        defer { leave.open() }
        let first = try await f.joinEndedAtItsAdmission(holdingTheOwedLeave: leave)
        try #require(await leave.waitForArrivals(1), "the refused join's leave was never owed")
        let firstDone = ProbeFlag(), secondDone = ProbeFlag()
        Task { _ = await first.result; firstDone.set() }
        let second = f.admit(attemptEnd: JoinAttemptEnd(), number: 2)
        Task { _ = await second.result; secondDone.set() }
        try await Task.sleep(for: .seconds(2))
        let boundWhileHeld = await f.adapter.membershipSessionIDs(for: f.player).contains(f.session)
        var line = "PROBE-R8 held 2s: boundWhileHeld=\(boundWhileHeld) secondDone=\(secondDone.value) firstDone=\(firstDone.value)"
        if secondDone.value { line += " second=\(await second.result)" }
        leave.open()
        let r1 = await first.result
        let r2 = await second.result
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        let st = await f.keeper.currentState()
        let entry = await f.keeper.entrySession(for: f.player)
        line += " | after: first=\(r1) second=\(r2) entry=\(String(describing: entry?.sessionID)) joins=\(st.joins) leaves=\(st.leaves)"
        print(line)
    }
}
```
