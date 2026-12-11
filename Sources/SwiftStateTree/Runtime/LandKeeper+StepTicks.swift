// Sources/SwiftStateTree/Runtime/LandKeeper+StepTicks.swift
//
// Driving a manually stepped land (#954 5c): with its loops off (`autoStartLoops: false`), a
// tick land runs a tick only when its caller calls `stepTickOnce()`. A join on a tick land
// commits at the land's next tick, so a caller that awaits the join before stepping waits for a
// tick that never comes. `stepTicks(until:maxTicks:)` runs the call and steps the ticks it needs,
// and fails with a named error past its limit instead of hanging. It is the bounded, explicit form
// of a virtual clock's auto-advance (kotlinx-coroutines' `runTest`, tokio's paused time): time
// moves only when the work in flight waits for it.

import Foundation

/// Why `LandKeeper.stepTicks(until:maxTicks:)` gave up.
public enum ManualTickError: Error, Equatable, Sendable {
    /// The operation wasn't answered after `afterTicks` stepped ticks. The operation is cancelled.
    case notAnswered(afterTicks: Int)
}

extension LandKeeper {
    /// Runs `operation` and steps this land's ticks until it returns, for a land whose loops are
    /// off. On a tick land a join commits at the land's next tick, so a join awaited before the
    /// land ticks never returns; this steps that tick. Use it for any call on a manually stepped
    /// land that waits for a tick: `join`, `TransportAdapter.performJoin`, a takeover (two ticks).
    ///
    /// A tick is stepped when a join waits for one, or when the operation has neither returned nor
    /// started a join within a short quiet period (a takeover's kicked leave, say). On a tickless
    /// land a join is answered in its own step, so nothing is stepped for it.
    ///
    /// - Parameters:
    ///   - operation: the call to run, as a child task.
    ///   - maxTicks: the most ticks to step. Past it the operation is cancelled and this throws
    ///     `ManualTickError.notAnswered(afterTicks:)`.
    /// - Returns: the operation's result; rethrows its error.
    public nonisolated func stepTicks<T: Sendable>(
        until operation: @escaping @Sendable () async throws -> T,
        maxTicks: Int = 16
    ) async throws -> T {
        let call = Task { try await operation() }
        // A keeper with no core (a re-evaluation keeper) has no tick to step.
        guard liveTurns != nil else { return try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() } }
        let port = testPort
        var ticks = 0
        while true {
            let answered = await Self.firstOf(call, port)
            if answered { return try await call.value }
            if Task.isCancelled { call.cancel(); return try await call.value }
            guard ticks < maxTicks else {
                call.cancel()
                throw ManualTickError.notAnswered(afterTicks: ticks)
            }
            await stepTickOnce()
            ticks += 1
        }
    }

    /// True once `call` has ended, false once a join waits for a tick or the quiet period ran
    /// out, whichever comes first. A `Task`'s value can't be cancelled, so the call's side is a
    /// watcher that outlives the race when the join side wins; it ends with the call.
    private static func firstOf<T: Sendable>(_ call: Task<T, any Error>, _ port: KeeperTestPort<State>) async -> Bool {
        let once = StepTicksOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            once.set(continuation)
            let joinSide = Task {
                _ = await port.waitForJoinsAwaitingTick(atLeast: 1, within: stepTicksQuietPeriod)
                once.resume(false)
            }
            Task {
                _ = try? await call.value
                once.resume(true)
                joinSide.cancel()
            }
        }
    }

    /// How long `stepTicks` waits for the operation to return or to start a join before it steps
    /// a tick anyway.
    static var stepTicksQuietPeriod: Duration { .milliseconds(500) }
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
