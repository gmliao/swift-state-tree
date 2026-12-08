// Sources/SwiftStateTurnsTesting/TurnDriver.swift
//
// The turn driver (#1136): what a test harness over a turn machine shares, whatever the machine.
// The loop "settle, check, step", its two bounds, the failure messages, and a call's handle. The
// keeper's harness (SwiftStateTreeTesting) is built on it. A target of its own, so none of it
// sits in the module that ships the core.

import Synchronization

/// How many steps the awaited thing may take. Part of a test's meaning; it counts steps only,
/// never time.
package struct StepBound: Sendable, Equatable {
    package let steps: Int

    package static func ticks(_ count: Int) -> StepBound { StepBound(steps: count) }
}

/// A harness's failure: what was awaited, and where things stand. Thrown, so the test stops at
/// the wait that failed.
package struct HarnessFailure: Error, CustomStringConvertible, Sendable, Equatable {
    package let description: String

    package init(_ description: String) { self.description = description }
}

/// How a settle ended.
package enum SettleOutcome: Sendable, Equatable {
    /// Nothing can run without the test.
    case settled
    /// The machine ended.
    case ended
    /// The hang bound ran out first.
    case hung
    /// The machine rests, but in a state the harness doesn't drive (a timer armed that would
    /// fire on its own); the text names it.
    case unsupported(String)
}

/// A gate a task waits on until it is opened. Opening is idempotent; a wait on an open gate
/// returns at once.
package final class HarnessGate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
        var nextID = 0
    }

    private let state = Mutex(State())

    package init() {}

    package var isOpen: Bool { state.withLock { $0.isOpen } }

    package func open() {
        let resumed: [CheckedContinuation<Bool, Never>] = state.withLock { state in
            state.isOpen = true
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in resumed { waiter.resume(returning: true) }
    }

    /// Waits until the gate opens.
    package func wait() async {
        _ = await wait(giveUp: nil)
    }

    /// Waits until the gate opens (true), or until `giveUp` returns (false). `giveUp` is the
    /// caller's bound, a sleep: the driver imports no clock of its own.
    package func wait(giveUp: (@Sendable () async -> Void)?) async -> Bool {
        await withCheckedContinuation { continuation in
            let id: Int? = state.withLock { state in
                if state.isOpen { return nil }
                defer { state.nextID += 1 }
                state.waiters[state.nextID] = continuation
                return state.nextID
            }
            guard let id else {
                continuation.resume(returning: true)
                return
            }
            guard let giveUp else { return }
            Task {
                await giveUp()
                self.state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: false)
            }
        }
    }
}

/// A count a task waits on until it reaches a value.
package final class HarnessCount: Sendable {
    private struct State {
        var value = 0
        var waiters: [(atLeast: Int, gate: HarnessGate)] = []
    }

    private let state = Mutex(State())

    package init() {}

    package var value: Int { state.withLock { $0.value } }

    package func add(_ delta: Int = 1) {
        let reached: [HarnessGate] = state.withLock { state in
            state.value += delta
            let reached = state.waiters.filter { $0.atLeast <= state.value }.map(\.gate)
            state.waiters.removeAll { $0.atLeast <= state.value }
            return reached
        }
        for gate in reached { gate.open() }
    }

    /// Waits until the count is at least `atLeast` (true), or until `giveUp` returns (false).
    package func wait(atLeast: Int, giveUp: (@Sendable () async -> Void)?) async -> Bool {
        let gate: HarnessGate? = state.withLock { state in
            if state.value >= atLeast { return nil }
            let gate = HarnessGate()
            state.waiters.append((atLeast, gate))
            return gate
        }
        guard let gate else { return true }
        return await gate.wait(giveUp: giveUp)
    }
}

/// A submitted call and its reply, read apart: the call was begun without waiting for its reply.
package final class HarnessCall<Reply: Sendable>: Sendable {
    package let label: String
    /// Private: a test reaches the reply through the harness, never the task, so it can't
    /// cancel a begun call (a cancellation isn't driven in this version).
    private let task: Task<Reply, any Error>
    /// Open once the call's task has ended, with a reply or a refusal.
    package let ended: HarnessGate

    package init(label: String, ended: HarnessGate, task: Task<Reply, any Error>) {
        self.label = label
        self.ended = ended
        self.task = task
    }

    package var isEnded: Bool { ended.isOpen }

    /// The call's reply, or the error it threw. For the harness: awaited once the call ended.
    package var reply: Reply {
        get async throws { try await task.value }
    }
}

/// The loop every harness advance runs: settle, check, step. A step happens only at a settled
/// point, so the number of steps a test sees doesn't depend on how the scheduler ran the work
/// between them.
package enum TurnDriver {
    /// The hang bound: it guards a settle that never comes. Not a timing assumption: a settle
    /// returns as soon as the machine rests.
    package static let hangBound: Duration = .seconds(60)

    /// Advances until `reached`. Returns the steps taken.
    /// - `stepName`: what one step is called ("tick"); nil for a machine with no step.
    /// - `hangBound`: the bound `settle` ran under, for the message.
    /// - `settle`: the machine's settle wait, bounded by the hang bound.
    /// - `reached`: read at a settled point only.
    /// - `step`: one step (one tick); nil when the machine has none (a tickless land), where a
    ///   settled point that hasn't reached the awaited thing never will.
    /// - `whenEnded`: what an ended machine means for this wait; true when the awaited thing
    ///   is decided by the end itself (a call the end refused). The default fails.
    /// - `standing`: where things stand, for a failure's message.
    package static func advance(
        awaiting what: String,
        within bound: StepBound,
        stepName: String?,
        stepsSoFar: Int,
        hangBound: Duration,
        settle: () async -> SettleOutcome,
        reached: () async throws -> Bool,
        step: (() async -> Void)?,
        whenEnded: () async throws -> Bool = { false },
        standing: () async -> String
    ) async throws -> Int {
        var stepped = 0
        while true {
            // A machine with no step (a tickless land) settles before nothing in particular.
            let point = stepName.map { "settling before \($0) \(stepsSoFar + stepped + 1)" } ?? "settling"
            switch await settle() {
            case .settled:
                break
            case .ended:
                if try await whenEnded() { return stepped }
                throw HarnessFailure("awaited \(what); \(point): the land ended")
            case let .unsupported(why):
                throw HarnessFailure("awaited \(what); \(point): \(why)")
            case .hung:
                throw HarnessFailure("awaited \(what); \(point): not settled after \(hangBound); \(await standing()); hold it or let it finish")
            }
            if try await reached() { return stepped }
            guard let step else {
                throw HarnessFailure("awaited \(what); the tickless land is settled and nothing can run; \(await standing())")
            }
            guard stepped < bound.steps else {
                throw HarnessFailure("awaited \(what); unanswered after \(stepped) \(stepName ?? "step")(s); \(await standing())")
            }
            await step()
            stepped += 1
        }
    }
}
