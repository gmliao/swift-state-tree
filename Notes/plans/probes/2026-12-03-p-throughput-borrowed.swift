// P-throughput-borrowed, a probe for the K2-2 4d-5 plan (Notes/plans/2026-12-03-k2-2-4d-5-cutover.md,
// rev 4): the job throughput of a keeper that borrows its core's default actor executor, against
// a keeper and a core that are two default actors (today's shape). Throwaway: not part of any
// target. Numbers come from the 7600X only, release build, never the cloud worker or the Mac:
//
//   swift --version > toolchain.txt
//   swiftc -O 2026-12-03-p-throughput-borrowed.swift -o p-throughput-borrowed
//   ./p-throughput-borrowed | tee p-throughput-borrowed.txt
//
// The patterns are P-throughput's (2026-12-03-p-throughput.swift), for 100 and 1000 lands, the
// median of 5 runs in jobs per second:
//   outside: each land's caller task awaits 2000 calls into the keeper;
//   hop:     each call into the keeper hops on into the land's core and back (borrowed: the same
//            executor; default actors: two executors);
//   fan-in:  8 caller tasks per land, 250 calls each, at once.
// and the ratio borrowed / default actors for each.
//
// Expected: every ratio printed; the plan's bar is a ratio of at least 0.8 for all three
// patterns at both scales. The question it settles: whether an actor that declares
// `unownedExecutor` as another default actor's still takes the runtime's default-actor paths.
import Foundation

/// The core: a default actor, whose executor the keeper borrows.
actor BorrowedCore {
    var steps = 0
    func step() -> Int { steps += 1; return 1 }
}

/// The keeper: it declares its executor as its core's.
actor BorrowedKeeper {
    nonisolated let core = BorrowedCore()
    nonisolated var unownedExecutor: UnownedSerialExecutor { core.unownedExecutor }
    var count = 0
    func work() -> Int { count += 1; return count }
    func hop() async -> Int { count += await core.step(); return count }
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
            var borrowedRuns: [Double] = [], defaultRuns: [Double] = []
            for _ in 0..<5 {
                let objects = (0..<lands).map { _ in BorrowedKeeper() }
                borrowedRuns.append(await measure(lands, callers: callers) { i, calls in
                    for _ in 0..<calls { _ = pattern == "hop" ? await objects[i].hop() : await objects[i].work() }
                })
                let defaults = (0..<lands).map { _ in DefaultKeeper() }
                defaultRuns.append(await measure(lands, callers: callers) { i, calls in
                    for _ in 0..<calls { _ = pattern == "hop" ? await defaults[i].hop() : await defaults[i].work() }
                })
            }
            let o = median(borrowedRuns), d = median(defaultRuns)
            print("\(pattern), \(lands) lands: borrowed executors \(Int(o)) jobs/s, default actors \(Int(d)) jobs/s, ratio \(String(format: "%.2f", o / d))")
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
