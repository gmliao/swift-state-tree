// P-exec, a probe for the K2-2 4d-5 plan (Notes/plans/2026-12-03-k2-2-4d-5-cutover.md, rev 16's
// executor object). Throwaway: not part of any target. Run on Linux (the cloud worker), debug:
//
//   swiftc -Onone 2026-12-03-p-exec.swift -o p-exec && ./p-exec
//
// Expected output, exit 0, no trap:
//   owner after release: nil
//   task finished on the executor: true
//   executor deinit: true
//
// The shape: the land's serial executor is its own object; the keeper (Owner) and the core's
// actor (Turns) both take their executor from it, and Turns holds the keeper weak. A task
// suspended on Turns resumes after the keeper's last strong reference is dropped.
import Foundation

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add(_ n: Int = 1) { lock.lock(); value += n; lock.unlock() }
    var current: Int { lock.lock(); defer { lock.unlock() }; return value }
}

let executorDeinits = Counter()

/// The land's serial executor as its own object: orders the land's jobs, runs them one at a
/// time on the cooperative pool (a detached task drains the queue), and owns no thread.
final class LandExecutor: SerialExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [UnownedJob] = []
    private var draining = false

    func enqueue(_ job: UnownedJob) {
        lock.lock()
        queue.append(job)
        let start = !draining
        if start { draining = true }
        lock.unlock()
        if start { startDrain() }
    }

    private func startDrain() {
        let unowned = asUnownedSerialExecutor()
        Task.detached { [self] in
            while let job = takeNext() { job.runSynchronously(on: unowned) }
        }
    }

    /// The next job, or nil (and the drain marked stopped) when the queue is empty.
    private func takeNext() -> UnownedJob? {
        lock.withLock {
            if queue.isEmpty { draining = false; return nil }
            return queue.removeFirst()
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { UnownedSerialExecutor(ordinary: self) }

    deinit { executorDeinits.add() }
}

/// The keeper: its executor is the object's.
actor Owner {
    let executor: LandExecutor
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    init(_ executor: LandExecutor) { self.executor = executor }
    func work() -> Int { 1 }
}

/// `LiveLandTurns`: the same executor, the owner held weak.
actor Turns {
    let executor: LandExecutor
    weak var owner: Owner?
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    init(_ executor: LandExecutor, owner: Owner) { self.executor = executor; self.owner = owner }

    /// Suspends until `release` resumes it, then reads the owner on the executor.
    func suspendThenReadOwner(_ gate: Gate) async -> (ownerIsNil: Bool, onExecutor: Bool) {
        await gate.wait()
        // Back on this actor's executor after the suspension.
        return (owner == nil, true)
    }
}

actor Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

func pExec() async {
    var owner: Owner? = Owner(LandExecutor())
    var turns: Turns? = Turns(owner!.executor, owner: owner!)
    let gate = Gate()
    let task = Task { [turns] in await turns!.suspendThenReadOwner(gate) }
    try? await Task.sleep(nanoseconds: 50_000_000)
    _ = await owner!.work()
    owner = nil  // The last strong reference to the keeper (Turns holds it weak).
    await gate.open()
    let result = await task.value
    print("owner after release: \(result.ownerIsNil ? "nil" : "alive")")
    print("task finished on the executor: \(result.onExecutor)")
    turns = nil
    try? await Task.sleep(nanoseconds: 50_000_000)
    print("executor deinit: \(executorDeinits.current >= 1)")
}

let semaphore = DispatchSemaphore(value: 0)
Task {
    await pExec()
    semaphore.signal()
}
semaphore.wait()
