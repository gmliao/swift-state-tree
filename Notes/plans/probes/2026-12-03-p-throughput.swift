// P-throughput, a probe for the K2-2 4d-5 plan (Notes/plans/2026-12-03-k2-2-4d-5-cutover.md, Review
// on #1017, should 1): what the executor object costs in job throughput against default actors.
// Throwaway: not part of any target. Numbers come from the 7600X only (perf host), release build,
// never the cloud worker or the Mac:
//
//   swift --version > toolchain.txt
//   swiftc -O 2026-12-03-p-throughput.swift -o p-throughput
//   ./p-throughput | tee p-throughput.txt
//
// It prints, for 100 and 1000 lands, the median of 5 runs, in jobs per second, of two patterns:
//   outside: each land's caller task awaits 2000 calls into the land's keeper actor (one enqueue
//            per call, as a transport or adapter entry does);
//   hop:     each call into the keeper hops on into the core's actor of the same land and back
//            (the keeper/LiveLandTurns pair). Executor objects: both actors share one object;
//            default actors: two default executors.
//   fan-in:  8 caller tasks per land each await 250 calls into the keeper actor at once (2000
//            calls per land), so the land's queue holds several jobs and the executor object's
//            lock is contended, as a land's transport, adapter and loops are.
// and the ratio executor objects / default actors for each.
//
// Expected: every ratio printed; the plan's bar is a ratio of at least 0.8 for all three patterns
// at both scales (see the plan's Gates for what happens below it).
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
    private var head = 0  // next job to run; O(1) take under fan-in (no removeFirst)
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
            if head == queue.count {
                queue.removeAll(keepingCapacity: true)
                head = 0
                draining = false
                return nil
            }
            let job = queue[head]
            head += 1
            return job
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { UnownedSerialExecutor(ordinary: self) }

    deinit { executorDeinits.add() }
}

actor ObjectKeeper {
    let executor: LandExecutor
    let core: ObjectCore
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    init(_ executor: LandExecutor) { self.executor = executor; self.core = ObjectCore(executor) }
    var count = 0
    func work() -> Int { count += 1; return count }
    func hop() async -> Int { count += await core.step(); return count }
}

actor ObjectCore {
    let executor: LandExecutor
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    init(_ executor: LandExecutor) { self.executor = executor }
    var steps = 0
    func step() -> Int { steps += 1; return 1 }
}

actor DefaultKeeper {
    let core = DefaultCore()
    var count = 0
    func work() -> Int { count += 1; return count }
    func hop() async -> Int { count += await core.step(); return count }
}

actor DefaultCore {
    var steps = 0
    func step() -> Int { steps += 1; return 1 }
}

let callsPerLand = 2000

let fanIn = 8

func measure(_ lands: Int, callers: Int = 1, _ run: @escaping @Sendable (Int, Int) async -> Void) async -> Double {
    let start = ContinuousClock.now
    await withTaskGroup(of: Void.self) { group in
        for i in 0..<lands {
            for _ in 0..<callers { group.addTask { await run(i, callsPerLand / callers) } }
        }
    }
    let elapsed = ContinuousClock.now - start
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    return Double(lands * callsPerLand) / seconds
}

func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }

func pThroughput() async {
    for lands in [100, 1000] {
        for pattern in ["outside", "hop", "fan-in"] {
            let callers = pattern == "fan-in" ? fanIn : 1
            var objectRuns: [Double] = [], defaultRuns: [Double] = []
            for _ in 0..<5 {
                let objects = (0..<lands).map { _ in ObjectKeeper(LandExecutor()) }
                objectRuns.append(await measure(lands, callers: callers) { i, calls in
                    for _ in 0..<calls { _ = pattern == "hop" ? await objects[i].hop() : await objects[i].work() }
                })
                let defaults = (0..<lands).map { _ in DefaultKeeper() }
                defaultRuns.append(await measure(lands, callers: callers) { i, calls in
                    for _ in 0..<calls { _ = pattern == "hop" ? await defaults[i].hop() : await defaults[i].work() }
                })
            }
            let o = median(objectRuns), d = median(defaultRuns)
            print("\(pattern), \(lands) lands: executor objects \(Int(o)) jobs/s, default actors \(Int(d)) jobs/s, ratio \(String(format: "%.2f", o / d))")
        }
    }
    print("cores: \(ProcessInfo.processInfo.activeProcessorCount)")
}

let semaphore = DispatchSemaphore(value: 0)
Task {
    await pThroughput()
    semaphore.signal()
}
semaphore.wait()
