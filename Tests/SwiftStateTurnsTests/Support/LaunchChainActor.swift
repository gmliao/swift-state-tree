import Foundation
import SwiftStateTurns

/// Runs `LaunchChainMachine` on the system clock; its workers return at once. `started` opens at
/// the chain's first worker, so a task that waits on it runs only beside a running chain.
actor LaunchChainActor: TurnActor {
    let core: TurnCore<LaunchChainMachine>
    nonisolated let started = ChainStarted()

    init() {
        core = TurnCore(LaunchChainMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: LaunchChainMachine.Effect) async -> LaunchChainMachine.Input? {
        started.open()
        switch effect {
        case .step: return .stepped
        case .gate: return nil
        }
    }

    func flush(_ outputs: consuming [Int]) {}

    var steps: Int { core.read { $0.steps } }
    var stopped: LaunchChainMachine.StopCause? { core.read { $0.stopped } }
    var launchYields: Int { core.launchYieldsForTesting }
}

/// A one-shot latch: `wait` returns once `open` was called.
final class ChainStarted: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let toResume: [CheckedContinuation<Void, Never>]? = lock.withLock {
            guard !isOpen else { return nil }
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        toResume?.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}
