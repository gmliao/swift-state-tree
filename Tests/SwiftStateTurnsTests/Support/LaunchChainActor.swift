import Foundation
import SwiftStateTurns

/// Runs `LaunchChainMachine` on the system clock; its workers return at once. `started` opens at
/// the chain's first committed step (its output's flush), so a task that waits on it runs only
/// beside a running chain (Review r6 on #1074).
actor LaunchChainActor: TurnActor {
    let core: TurnCore<LaunchChainMachine>
    nonisolated let started = ChainStarted()

    init() {
        core = TurnCore(LaunchChainMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: LaunchChainMachine.Effect) async -> LaunchChainMachine.Input? {
        switch effect {
        case .step: return .stepped
        case .gate: return nil
        }
    }

    func flush(_ outputs: consuming [Int]) {
        if outputs.contains(LaunchChainMachine.firstStep) { started.open() }
    }

    var steps: Int { core.read { $0.steps } }
    var stopped: LaunchChainMachine.StopCause? { core.read { $0.stopped } }
    var launchYields: Int { core.ownJobYieldsForTesting }
    /// The core's own jobs started, per site (#1076).
    var ownJobStarts: OwnJobStarts { core.ownJobStartsForTesting }
}

/// A one-shot latch: `wait` returns true once `open` was called, or false when its task is
/// cancelled first.
final class ChainStarted: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var nextWaiter = 0
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]

    func open() {
        let toResume: [CheckedContinuation<Bool, Never>]? = lock.withLock {
            guard !isOpen else { return nil }
            isOpen = true
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        toResume?.forEach { $0.resume(returning: true) }
    }

    func wait() async -> Bool {
        let id: Int = lock.withLock {
            nextWaiter += 1
            return nextWaiter
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let now: Bool? = lock.withLock {
                    if isOpen { return true }
                    if Task.isCancelled { return false }
                    waiters[id] = continuation
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.resume(returning: false)
        }
    }
}
