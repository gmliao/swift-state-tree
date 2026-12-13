// Examples/Demo/Tests/DemoContentTests/HangBoundTests.swift
//
// The hang bound helper (#1334): a wait that ends returns its result, and one that never does
// ends at a named failure instead of holding the job.

import Foundation
import Testing

@Suite("The hang bound helper ends a wait that never returns", .timeLimit(.minutes(2)))
struct HangBoundTests {
    @Test("A call that returns in time gives its result")
    func returnsInTime() async throws {
        let value = try await boundedCall("a quick call") { 42 }
        #expect(value == 42)
    }

    @Test("A call that throws in time throws its own error")
    func throwsItsOwnError() async {
        struct Boom: Error {}
        await #expect(throws: Boom.self) { try await boundedCall("a failing call") { throw Boom() } as Int }
    }

    @Test("A call that never returns ends at HangBoundExpired naming it, though it ignores cancellation")
    func expires() async throws {
        let gate = Gate()
        do {
            _ = try await boundedCall("a call that waits for a gate nobody opens", within: .milliseconds(100)) { await gate.wait() }
            Issue.record("the call should have expired")
        } catch let expired as HangBoundExpired {
            #expect(expired.what == "a call that waits for a gate nobody opens")
        }
        await gate.open()
    }

    @Test("A wait that never returns is recorded as an issue naming it")
    func waitRecordsAnIssue() async {
        let gate = Gate()
        await withKnownIssue("the wait runs past its bound") {
            await boundedWait("a wait on a gate nobody opens", within: .milliseconds(100)) { await gate.wait() }
        }
        await gate.open()
    }
}

/// A wait that ignores cancellation until opened.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
