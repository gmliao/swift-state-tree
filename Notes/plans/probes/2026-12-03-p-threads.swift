// P-threads, a probe for the K2-2 4d-5 plan (Notes/plans/2026-12-03-k2-2-4d-5-cutover.md): the
// executor object only serializes. Throwaway: not part of any target. Run on Linux (the cloud
// worker), release:
//
//   swiftc -O 2026-12-03-p-threads.swift -o p-threads && ./p-threads
//
// Expected: each "Threads:" line at the cooperative pool's size plus the process's fixed threads
// (about the core count plus a few), the executor-object lines within a few of the default-actor
// lines, and no growth from 100 to 1000 lands. The last line prints the core count.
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

func threadCount() -> String {
    #if os(Linux)
    let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
    return status.split(separator: "\n").first { $0.hasPrefix("Threads:") }.map(String.init) ?? "Threads: ?"
    #else
    return "Threads: (Linux only)"
    #endif
}

actor DefaultLand { func work() -> Int { 1 } }

func pThreads() async {
    for lands in [100, 1000] {
        let owners = (0..<lands).map { _ in Owner(LandExecutor()) }
        let sample = Counter()
        await withTaskGroup(of: Void.self) { group in
            for owner in owners {
                group.addTask { for _ in 0..<1000 { _ = await owner.work() } }
            }
            group.addTask { try? await Task.sleep(nanoseconds: 20_000_000); print("executor objects, \(lands) lands: \(threadCount())"); sample.add() }
        }
        let defaults = (0..<lands).map { _ in DefaultLand() }
        await withTaskGroup(of: Void.self) { group in
            for land in defaults {
                group.addTask { for _ in 0..<1000 { _ = await land.work() } }
            }
            group.addTask { try? await Task.sleep(nanoseconds: 20_000_000); print("default actors, \(lands) lands: \(threadCount())") }
        }
    }
    print("cores: \(ProcessInfo.processInfo.activeProcessorCount)")
}

let semaphore = DispatchSemaphore(value: 0)
Task {
    await pThreads()
    semaphore.signal()
}
semaphore.wait()
