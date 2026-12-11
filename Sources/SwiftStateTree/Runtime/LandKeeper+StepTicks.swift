// Sources/SwiftStateTree/Runtime/LandKeeper+StepTicks.swift
//
// Driving a manually stepped land (#954 5c): with its loops off (`autoStartLoops: false`), a
// tick land runs a tick only when its caller calls `stepTickOnce()`. A join on a tick land
// commits at the land's next tick, so a caller that awaits the join before stepping waits for a
// tick that never comes. `stepTicks(until:maxTicks:)` runs the call and steps the ticks it needs,
// and fails with a named error past its limits instead of hanging. It is the bounded, explicit form
// of a virtual clock's auto-advance (kotlinx-coroutines' `runTest`, tokio's paused time): time
// moves only on an event, when the work in flight waits for a tick, never after a delay, so the
// ticks a caller gets don't depend on the machine's speed. Wall-clock time only gives up.

import Foundation

/// Why `LandKeeper.stepTicks(until:maxTicks:)` gave up.
public enum ManualTickError: Error, Equatable, Sendable {
    /// The operation wasn't answered within the limits: after `maxTicks` stepped ticks, or by the
    /// deadline with no join waiting for a tick. `afterTicks`: the ticks stepped. The operation
    /// is cancelled.
    case notAnswered(afterTicks: Int)
}

extension LandKeeper {
    /// Runs `operation` and steps this land's ticks until it returns, for a land whose loops are
    /// off. On a tick land a join commits at the land's next tick, so a join awaited before the
    /// land ticks never returns; this steps that tick. Use it for any call on a manually stepped
    /// land that waits for a tick: `join`, `TransportAdapter.performJoin`, a takeover (two ticks).
    ///
    /// A tick is stepped only when a join waits for one: its input turn is pending, the keeper's
    /// `joinsAwaitingTick` count. Nothing is stepped after a delay. On a tickless land a join is answered in its own step, so nothing is
    /// stepped for it. The count is the keeper's test-port wait (`KeeperTestPort`), which this
    /// public method reads, so that wait stays in the library's runtime, not only its tests.
    ///
    /// - Parameters:
    ///   - operation: the call to run, as a child task.
    ///   - maxTicks: the most ticks to step.
    ///   - deadline: how long to wait, in all, for the operation to return or for a join to wait for
    ///     a tick. It only gives up; it never steps a tick.
    /// - Returns: the operation's result; rethrows its error.
    /// - Throws: `ManualTickError.notAnswered(afterTicks:)` past `maxTicks` or the deadline; the
    ///   operation is cancelled.
    public nonisolated func stepTicks<T: Sendable>(
        until operation: @escaping @Sendable () async throws -> T,
        maxTicks: Int = 16,
        within deadline: Duration = .seconds(30)
    ) async throws -> T {
        let call = Task { try await operation() }
        // A keeper with no core (a re-evaluation keeper) has no tick to step.
        guard liveTurns != nil else { return try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() } }
        let port = testPort
        let end = ContinuousClock.now + deadline
        var ticks = 0
        while true {
            let remaining = end - ContinuousClock.now
            guard remaining > .zero else {
                call.cancel()
                throw ManualTickError.notAnswered(afterTicks: ticks)
            }
            let answered = await Self.firstOf(call, port, within: remaining)
            if answered { return try await call.value }
            // Neither: the deadline ran out with no join waiting, or a join waits for its tick.
            guard ContinuousClock.now < end else {
                call.cancel()
                throw ManualTickError.notAnswered(afterTicks: ticks)
            }
            if Task.isCancelled { call.cancel(); return try await call.value }
            guard ticks < maxTicks else {
                call.cancel()
                throw ManualTickError.notAnswered(afterTicks: ticks)
            }
            await stepTickOnce()
            ticks += 1
        }
    }

    /// True once `call` has ended, false once a join waits for a tick or `bound` ran out,
    /// whichever comes first. A `Task`'s value can't be cancelled, so the call's side is a
    /// watcher that outlives the race when the join side wins; it ends with the call.
    private static func firstOf<T: Sendable>(_ call: Task<T, any Error>, _ port: KeeperTestPort<State>, within bound: Duration) async -> Bool {
        let once = StepTicksOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            once.set(continuation)
            let joinSide = Task {
                _ = await port.waitForJoinsAwaitingTick(atLeast: 1, within: bound)
                once.resume(false)
            }
            Task {
                _ = try? await call.value
                once.resume(true)
                joinSide.cancel()
            }
        }
    }
}

/// Resumes a continuation once, from whichever side finishes first.
private final class StepTicksOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    func set(_ continuation: CheckedContinuation<Bool, Never>) { lock.withLock { self.continuation = continuation } }

    func resume(_ value: Bool) {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: value)
    }
}
