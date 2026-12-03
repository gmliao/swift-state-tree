// Tests/SwiftStateTreeTests/KeyedGatesTests.swift

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

private final class CountedGate {}

@Suite("Keyed gates: keys are unique, and a duplicate or unregistered key is an issue")
struct KeyedGatesTests {
    @Test("freshKey hands out distinct keys, each with its own gate, under concurrent callers")
    func freshKeysAreDistinct() async {
        let gates = KeyedGates(firstKey: 1) { CountedGate() }
        let keys = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<200 { group.addTask { gates.freshKey() } }
            return await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(Set(keys).count == 200)
        #expect(Set(keys.map { ObjectIdentifier(gates.gate($0)) }).count == 200)
    }

    @Test("A key freshKey didn't hand out records an issue")
    func unknownKeyIsAnIssue() {
        let gates = KeyedGates(firstKey: 1) { CountedGate() }
        _ = gates.freshKey()
        withKnownIssue("a literal key") {
            _ = gates.gate(9_999)
        }
    }

    @Test("A key registered twice records an issue; a built key is registered once")
    func duplicateRegistrationIsAnIssue() {
        let gates = KeyedGates<String, CountedGate> { CountedGate() }
        let id = gates.fresh { "room-\($0)" }
        #expect(gates.registeredGate(id) != nil)
        #expect(gates.registeredGate("room-unregistered") == nil, "a lenient lookup lets other keys through")
        withKnownIssue("the same key from two tests") {
            gates.register(id)
        }
    }
}


/// The counter a cancelled poll's condition bumps (the poll helper's cancel case).
private final class PollCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() -> Bool { lock.withLock { count += 1 }; return false }
    var value: Int { lock.withLock { count } }
}

@Suite("pollUntil stops when its task is cancelled")
struct PollUntilCancellationTests {
    /// A cancelled task's sleep throws at once, so a poll that ignores the cancel re-checks its
    /// condition in a busy loop until its hang bound (60 s at full CPU).
    @Test("A cancelled poll checks its condition a bounded number of times and returns false")
    func cancelledPollStops() async {
        let count = PollCount()
        let poll = Task { await pollUntil { count.bump() } } // wall-clock: the case is the poll helper itself, cancelled before it sleeps
        poll.cancel()
        let outcome = await raceDeadline(.seconds(10)) { await poll.value }
        guard case .finished(.success(let held)) = outcome else {
            Issue.record("the cancelled poll didn't return within the bound")
            return
        }
        #expect(!held)
        #expect(count.value <= 3, "the condition was checked \(count.value) times")
    }
}
