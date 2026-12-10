// probe: swiftc -swift-version 5 -O -parse-as-library, output varies
// P-E3 (B2 plan rev 0.2, §4.2): E2's keeper seam split in two, a base endpoint protocol (no
// associatedtype) and a refining local-only one; the adapter holds one `any Refined`. Compared
// with E2's single protocol: an await of a base requirement, an await of a refined one, and
// assumeIsolated, through the split existential and through the single one.
import Foundation

protocol StateNodeProtocol: Sendable { init() }
struct S1: StateNodeProtocol { var x = 1 }

// The split: the public endpoint surface, and the package local-only refinement.
protocol EndpointKeeper: Actor {
    func leave(_ n: Int) async throws -> Int
}
protocol LocalKeeperPort: EndpointKeeper {
    func bump() -> Int
}
// E2's shape: one protocol with both.
protocol SingleKeeperPort: Actor {
    func leave(_ n: Int) async throws -> Int
    func bump() -> Int
}

actor LandKeeper<State: StateNodeProtocol>: LocalKeeperPort, SingleKeeperPort {
    var state = State()
    var n = 0
    func leave(_ m: Int) async throws -> Int { n &+= m; return n }
    func bump() -> Int { n &+= 1; return n }
}

actor SplitAdapter {
    let keeper: any LocalKeeperPort
    init(keeper: any LocalKeeperPort) { self.keeper = keeper }
    nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }
    func base(_ n: Int) async -> Int { var s = 0; for _ in 0..<n { s &+= (try? await keeper.leave(1)) ?? 0 }; return s }
    func refined(_ n: Int) async -> Int { var s = 0; for _ in 0..<n { s &+= await keeper.bump() }; return s }
    func assume(_ n: Int) -> Int { var s = 0; for _ in 0..<n { s &+= keeper.assumeIsolated { $0.bump() } }; return s }
}

actor SingleAdapter {
    let keeper: any SingleKeeperPort
    init(keeper: any SingleKeeperPort) { self.keeper = keeper }
    nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }
    func base(_ n: Int) async -> Int { var s = 0; for _ in 0..<n { s &+= (try? await keeper.leave(1)) ?? 0 }; return s }
    func refined(_ n: Int) async -> Int { var s = 0; for _ in 0..<n { s &+= await keeper.bump() }; return s }
    func assume(_ n: Int) -> Int { var s = 0; for _ in 0..<n { s &+= keeper.assumeIsolated { $0.bump() } }; return s }
}

func ns(_ body: () async -> Int) async -> Double {
    let t0 = DispatchTime.now().uptimeNanoseconds
    _ = await body()
    return Double(DispatchTime.now().uptimeNanoseconds - t0)
}

@main struct Main {
    static func main() async {
        let sp = SplitAdapter(keeper: LandKeeper<S1>())
        let si = SingleAdapter(keeper: LandKeeper<S1>())
        let n = 2_000_000
        for round in 1...3 {
            let a = await ns { await sp.base(n) } / Double(n)
            let b = await ns { await si.base(n) } / Double(n)
            let c = await ns { await sp.refined(n) } / Double(n)
            let d = await ns { await si.refined(n) } / Double(n)
            let e = await ns { await sp.assume(n) } / Double(n)
            let f = await ns { await si.assume(n) } / Double(n)
            print(String(format: "E3 round %d ns/call: base await split %.2f single %.2f; refined await split %.2f single %.2f; assumeIsolated split %.2f single %.2f", round, a, b, c, d, e, f))
        }
    }
}
