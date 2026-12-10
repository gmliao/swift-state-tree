// probe: swiftc -parse-as-library
// P-E1b (B2 plan rev 0.2, §4), E1 with a mismatched keeper: a generic typealias over a non-generic actor keeps `TransportAdapter<S>` spellings.
protocol StateNodeProtocol: Sendable { init() }
struct S1: StateNodeProtocol { var x = 1 }
struct S2: StateNodeProtocol { var y = 2 }

actor LandKeeper<State: StateNodeProtocol> { var state = State() }

actor AdapterCore {
    let stateType: any StateNodeProtocol.Type
    init<State: StateNodeProtocol>(keeper: LandKeeper<State>, landID: String) { stateType = State.self }
    nonisolated var landName: String { "\(stateType)" }
}

typealias TransportAdapter<State: StateNodeProtocol> = AdapterCore

extension TransportAdapter {
    func ping() -> Int { 1 }
}
protocol Delegate: Actor { func ping() -> Int }
extension TransportAdapter: Delegate {}

@main struct Main {
    static func main() async {
        let k = LandKeeper<S1>()
        let a = TransportAdapter<S1>(keeper: k, landID: "x")
        let b: TransportAdapter<S1> = .init(keeper: LandKeeper<S2>(), landID: "y")
        let t: Any.Type = TransportAdapter<S1>.self
        func takes<St: StateNodeProtocol>(_ a: TransportAdapter<St>, _ k: LandKeeper<St>) {}
        takes(a, k)
        print("E1 construct:", a.landName, "dotInit:", b.landName, "metatype:", t, "ping:", await a.ping())
        print("E1 same type for any State:", TransportAdapter<S1>.self == AdapterCore.self)
    }
}
