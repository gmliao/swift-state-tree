// probe: swiftc -swift-version 5 -O -parse-as-library, output varies
// P-E2 (B2 plan rev 0.2, §4.2): a non-generic adapter holds its keeper as `any AdapterKeeperPort` (an Actor protocol),
// shares the keeper's executor, calls assumeIsolated through the existential, and prices the call.
import Foundation

protocol StateNodeProtocol: Sendable { init() }
struct S1: StateNodeProtocol { var x = 1 }

protocol AdapterKeeperPort: Actor {
    func currentStateErased() -> any StateNodeProtocol
    func bump() -> Int
    func syncInTurn(_ body: () -> Void)
}

actor LandKeeper<State: StateNodeProtocol>: AdapterKeeperPort {
    var state = State()
    var n = 0
    func currentStateErased() -> any StateNodeProtocol { state }
    func bump() -> Int { n &+= 1; return n }
    func syncInTurn(_ body: () -> Void) { body() }
}

actor ErasedAdapter {
    let keeper: any AdapterKeeperPort
    init(keeper: any AdapterKeeperPort) { self.keeper = keeper }
    nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }

    func viaAssumeIsolated() -> Int {
        keeper.assumeIsolated { k in k.bump() }   // opened existential, same executor
    }
    func loopAwait(_ n: Int) async -> Int {
        var s = 0
        for _ in 0..<n { s &+= await keeper.bump() }
        return s
    }
    func loopAssume(_ n: Int) -> Int {
        var s = 0
        for _ in 0..<n { s &+= keeper.assumeIsolated { $0.bump() } }
        return s
    }
}

actor GenericAdapter<State: StateNodeProtocol> {
    let keeper: LandKeeper<State>
    init(keeper: LandKeeper<State>) { self.keeper = keeper }
    nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }
    func loopAwait(_ n: Int) async -> Int {
        var s = 0
        for _ in 0..<n { s &+= await keeper.bump() }
        return s
    }
    func loopAssume(_ n: Int) -> Int {
        var s = 0
        for _ in 0..<n { s &+= keeper.assumeIsolated { $0.bump() } }
        return s
    }
}

/// The keeper calling back into the adapter inside its own turn, synchronously.
extension LandKeeper {
    func turnCallsAdapter(_ a: ErasedAdapter) -> Int {
        a.assumeIsolated { $0.viaAssumeIsolated() }
    }
}

func ns(_ body: () async -> Int) async -> (Double, Int) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let r = await body()
    return (Double(DispatchTime.now().uptimeNanoseconds - t0), r)
}

@main struct Main {
    static func main() async {
        let k = LandKeeper<S1>()
        let e = ErasedAdapter(keeper: k)
        print("E2 assumeIsolated via any:", await e.viaAssumeIsolated())
        print("E2 keeper turn -> adapter (same executor, sync):", await k.turnCallsAdapter(e))
        print("E2 erased state:", type(of: await k.currentStateErased()))
        let g = GenericAdapter(keeper: LandKeeper<S1>())
        let n = 2_000_000
        for round in 1...3 {
            let (ea, _) = await ns { await e.loopAwait(n) }
            let (ga, _) = await ns { await g.loopAwait(n) }
            let (es, _) = await ns { await e.loopAssume(n) }
            let (gs, _) = await ns { await g.loopAssume(n) }
            print(String(format: "E2 round %d ns/call: await any %.2f, await generic %.2f, assumeIsolated any %.2f, assumeIsolated generic %.2f", round, ea / Double(n), ga / Double(n), es / Double(n), gs / Double(n)))
        }
    }
}
