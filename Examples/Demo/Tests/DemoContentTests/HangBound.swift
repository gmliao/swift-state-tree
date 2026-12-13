// Examples/Demo/Tests/DemoContentTests/HangBound.swift
//
// A bound for a test's wait on an event that a regression may never send (#1334). Without one,
// the wait holds the job until its 30-minute timeout and nothing names the test that hung;
// with one, the wait ends at an expectation that names it.
//
// The root package's tests use `withinHangBound` and `testHangBound` from its test-support
// target (`Tests/SwiftStateTreeTestSupport`), which no product exports, so the Examples packages
// can't import them. This is the same idea, kept small and local to this package.

import Foundation
import SwiftStateTree
import Testing

/// How long a wait may take before a test reports it hung. A wait that is going to end does so
/// in milliseconds; this only guards a wait that never will.
let exampleHangBound: Duration = .seconds(60)

/// A bounded wait that ran past its bound.
struct HangBoundExpired: Error, CustomStringConvertible {
    let what: String
    let bound: Duration
    var description: String { "\(what): still waiting after \(bound) (hang bound)" }
}

/// Resumes the caller once: with the body's result, or with `HangBoundExpired` when the bound
/// runs out first. The body runs in its own task and the bound doesn't await it, so a body that
/// ignores cancellation can't hold the caller past the bound.
private final class HangRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T, any Error>) { self.continuation = continuation }

    func setWork(_ task: Task<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        if continuation == nil { task.cancel() } else { work = task }
    }

    func setTimer(_ task: Task<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        if continuation == nil { task.cancel() } else { timer = task }
    }

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        let resume = continuation
        continuation = nil
        let timer = timer
        lock.unlock()
        guard let resume else { return }
        timer?.cancel()
        resume.resume(with: result)
    }

    func expire(_ error: HangBoundExpired) {
        lock.lock()
        let resume = continuation
        continuation = nil
        let work = work
        lock.unlock()
        guard let resume else { return }
        work?.cancel()
        resume.resume(throwing: error)
    }
}

/// Runs `body` and returns its result, or throws `HangBoundExpired(what)` when it takes longer
/// than `bound`. On the bound the body is cancelled and left to end on its own.
func boundedCall<T: Sendable>(
    _ what: String,
    within bound: Duration = exampleHangBound,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let race = HangRace<T>(continuation)
        race.setWork(Task {
            do { race.finish(.success(try await body())) } catch { race.finish(.failure(error)) }
        })
        race.setTimer(Task {
            try? await Task.sleep(for: bound)  // wall-clock: the hang bound itself, the limit on a wait that has no event to end it
            race.expire(HangBoundExpired(what: what, bound: bound))
        })
    }
}

/// `boundedCall` for a wait with no result: a wait that runs past the bound is recorded as an
/// issue naming `what`, and the test goes on. Returns whether the wait ended on its own.
@discardableResult
func boundedWait(
    _ what: String,
    within bound: Duration = exampleHangBound,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ wait: @escaping @Sendable () async -> Void
) async -> Bool {
    do {
        try await boundedCall(what, within: bound) { await wait() }
        return true
    } catch {
        Issue.record(Comment(rawValue: "\(error)"), sourceLocation: sourceLocation)
        return false
    }
}

/// One manual tick step of `keeper`, under the hang bound: a keeper that never finishes the step
/// is recorded as an issue naming it (the test goes on) instead of holding the job.
func stepOnce<State: StateNodeProtocol>(_ keeper: LandKeeper<State>, sourceLocation: SourceLocation = #_sourceLocation) async {
    await boundedWait("keeper.stepTickOnce()", sourceLocation: sourceLocation) { await keeper.stepTickOnce() }
}
