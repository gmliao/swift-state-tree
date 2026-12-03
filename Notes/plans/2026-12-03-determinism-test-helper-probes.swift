// Probes for Notes/plans/2026-12-03-determinism-test-helper.md (#854). Not built by the package.
// P1-P5: Tests/SwiftStateTreeTests/Probe854Tests.swift, copied in for one run and removed.

// Probe for the #854 plan (not committed): two live headless keepers on one script, compared per
// tick with the public hash. Which nondeterminism does each arrangement catch?

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct Probe854State: StateNodeProtocol {
    @Sync(.broadcast) var counter: Int = 0
    @Sync(.broadcast) var log: [String] = []
    @Sync(.broadcast) var stamp: Double = 0
    @Sync(.broadcast) var scores: [String: Int] = [:]
}

@Payload
struct Probe854Bump: ActionPayload {
    typealias Response = Probe854Ack
    let tag: String
}

@Payload
struct Probe854Ack: ResponsePayload { let ok: Bool }

/// A service with state: each call returns the next number.
final class Probe854Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

enum Probe854Flaw: String, CaseIterable, Sendable { case none, date, service, stateDictWalk, localDictWalk }

func probe854Land(_ flaw: Probe854Flaw) -> LandDefinition<Probe854State> {
    Land("probe854", using: Probe854State.self) {
        Rules {
            HandleAction(Probe854Bump.self) { state, action, ctx in
                state.counter += 1
                state.log.append(action.tag)
                switch flaw {
                case .date: state.stamp = Date().timeIntervalSince1970
                case .service: state.counter = ctx.services.get(Probe854Counter.self)!.next()
                default: break
                }
                return Probe854Ack(ok: true)
            }
        }
        Lifetime {
            OnInitialize { state, _ in
                for i in 0..<16 { state.scores["k\(i)"] = i }
            }
            Tick(every: .seconds(3600)) { state, _ in
                switch flaw {
                case .stateDictWalk:
                    // Order-dependent: the first key in iteration order.
                    if let first = state.scores.keys.first { state.log.append(first) }
                case .localDictWalk:
                    var local: [String: Int] = [:]
                    for i in 0..<16 { local["t\(i)"] = i }
                    if let first = local.keys.first { state.log.append(first) }
                default: break
                }
            }
        }
    }
}

/// One run's keeper: same land ID, so the same RNG seed.
func probe854Keeper(_ flaw: Probe854Flaw, services: LandServices) async -> LandKeeper<Probe854State> {
    let keeper = LandKeeper<Probe854State>(
        definition: probe854Land(flaw), initialState: Probe854State(),
        services: services, autoStartLoops: false, landID: "probe854:local")
    await keeper.awaitInitialization()
    try? await keeper.join(playerID: PlayerID("p"), clientID: ClientID("c"), sessionID: SessionID("s"))
    return keeper
}

/// Applies tick `t`'s inputs (an action on even ticks), steps one tick, returns the hash.
func probe854Step(_ keeper: LandKeeper<Probe854State>, _ t: Int) async -> String {
    if t % 2 == 0 {
        _ = try? await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: String(describing: Probe854Bump.self), payload: AnyCodable(Probe854Bump(tag: "t\(t)"))),
            playerID: PlayerID("p"), clientID: ClientID("c"), sessionID: SessionID("s"))
    }
    await keeper.stepTickOnce()
    return ReevaluationEngine.calculateStateHash(await keeper.currentState())
}

/// The first tick whose hashes differ, or nil. `lockstep`: both keepers alive and stepped
/// together; else A runs to the end and is released before B starts.
func probe854FirstDivergence(_ flaw: Probe854Flaw, lockstep: Bool, ticks: Int = 10) async -> Int? {
    var services = LandServices()
    services.register(Probe854Counter(), as: Probe854Counter.self)
    if lockstep {
        let a = await probe854Keeper(flaw, services: services)
        let b = await probe854Keeper(flaw, services: services)
        for t in 0..<ticks {
            let ha = await probe854Step(a, t), hb = await probe854Step(b, t)
            if ha != hb { return t }
        }
        return nil
    }
    var hashesA: [String] = []
    do {
        let a = await probe854Keeper(flaw, services: services)
        for t in 0..<ticks { hashesA.append(await probe854Step(a, t)) }
    }
    let b = await probe854Keeper(flaw, services: services)
    for t in 0..<ticks where await probe854Step(b, t) != hashesA[t] { return t }
    return nil
}

@Suite("Probe #854")
struct Probe854Tests {
    @Test("Per flaw and arrangement: how many of 20 sessions diverge, and at which tick first")
    func table() async {
        for flaw in Probe854Flaw.allCases {
            for lockstep in [false, true] {
                var caught = 0
                var firstTicks: Set<Int> = []
                for _ in 0..<20 {
                    if let t = await probe854FirstDivergence(flaw, lockstep: lockstep) { caught += 1; firstTicks.insert(t) }
                }
                print("PROBE854 flaw=\(flaw.rawValue) lockstep=\(lockstep) diverged=\(caught)/20 firstTicks=\(firstTicks.sorted())")
            }
        }
        let keeper = await probe854Keeper(.none, services: LandServices())
        var hashes: [String] = []
        for t in 0..<4 { hashes.append(await probe854Step(keeper, t)) }
        print("PROBE854 hashes(none, 4 ticks)=\(hashes) det=\(ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] ?? "unset")")
        print("PROBE854 argv=\(CommandLine.arguments)")
        let local = await probe854Keeper(.localDictWalk, services: LandServices())
        var localHashes: [String] = []
        for t in 0..<4 { localHashes.append(await probe854Step(local, t)) }
        print("PROBE854 localDictWalk hashes=\(localHashes)")
    }
}

// P6: a standalone swiftc program (swiftc -O -swift-version 6 dictorder2.swift).
/*
// Run A builds and walks a dictionary, then frees it; run B does the same. Does B's order differ
// from A's when A's storage is gone (its address may be reused)?
func run() -> [String] {
    var d: [String: Int] = [:]
    for i in 0..<16 { d["k\(i)"] = i }
    return Array(d.keys)
}
var differ = 0
for _ in 0..<1000 {
    let a = run()   // a's dictionary is freed when run() returns
    let b = run()
    if a != b { differ += 1 }
}
print("A vs B (A freed before B): \(differ)/1000 differ")
// Same, with the dictionaries built at the same capacity from a literal-sized reserve.
func runReserved() -> [String] {
    var d = [String: Int](minimumCapacity: 16)
    for i in 0..<16 { d["k\(i)"] = i }
    return Array(d.keys)
}
differ = 0
for _ in 0..<1000 { if runReserved() != runReserved() { differ += 1 } }
print("reserved capacity, A freed before B: \(differ)/1000 differ")
*/

// P7: a throwaway test, copied into Tests/SwiftStateTreeTests/ for one run (rev 3).
/*
// Probe for #854 rev 3 (not committed): do non-integral Doubles hash the same on macOS and Linux
// through fullStateSnapshot (makeFull) and the snapshot hash (FNV-1a64 over sorted-keys JSON)?
import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct Probe854DoubleState: StateNodeProtocol {
    @Sync(.broadcast) var tenth: Double = 0.1
    @Sync(.broadcast) var third: Double = 1.0 / 3.0
    @Sync(.broadcast) var tiny: Double = 1e-7
    @Sync(.broadcast) var large: Double = 1.0e300
    @Sync(.broadcast) var big: Double = 123456789.123456789
    @Sync(.broadcast) var negZero: Double = -0.0
    @Sync(.broadcast) var whole: Double = 2.0
    @Sync(.broadcast) var floatThird: Float = 1.0 / 3.0
    @Sync(.broadcast) var list: [Double] = [0.1, 0.2, 0.30000000000000004]
}

@Suite("Probe #854 doubles")
struct Probe854DoubleTests {
    @Test("Print each field's JSON and hash, and the whole state's hash")
    func doubles() throws {
        let state = Probe854DoubleState()
        let snapshot = try state.fullStateSnapshot()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for key in snapshot.values.keys.sorted() {
            let one = StateSnapshot(values: [key: snapshot.values[key]!])
            let data = try encoder.encode(one)
            print("PROBE854D \(key) json=\(String(decoding: data, as: UTF8.self)) hash=\(DeterministicHash.toHex64(DeterministicHash.fnv1a64(data)))")
        }
        print("PROBE854D state hash=\(ReevaluationEngine.calculateStateHash(state))")
    }
}
*/
