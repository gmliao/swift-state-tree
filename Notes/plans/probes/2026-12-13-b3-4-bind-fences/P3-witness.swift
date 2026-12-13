// B3-4 plan rev 1, probe P3 (Review's ask (a), Codex M2): does a conforming type's `Bool`
// method witness a protocol requirement that returns `Bool?` and has a default `nil`?
// Build and run: swiftc -o /tmp/p3 P3-witness.swift && /tmp/p3
public protocol Transport: Sendable {
    func isLiveConnection(_ session: String, generation: UInt64) -> Bool?
}
extension Transport {
    public func isLiveConnection(_ session: String, generation: UInt64) -> Bool? { nil }
}

/// Rev 0.1's shape: a non-public method returning `Bool` (not `Bool?`).
public struct MismatchedTransport: Transport {
    public init() {}
    func isLiveConnection(_ session: String, generation: UInt64) -> Bool { false }
}

/// Rev 1's shape: a public method with the requirement's exact type.
public struct WitnessTransport: Transport {
    public init() {}
    public func isLiveConnection(_ session: String, generation: UInt64) -> Bool? { false }
}

let mismatched = MismatchedTransport()
let existentialA: any Transport = mismatched
print("mismatched, concrete:", mismatched.isLiveConnection("s", generation: 1) as Bool)
print("mismatched, through any Transport:", existentialA.isLiveConnection("s", generation: 1) as Any)
let witness = WitnessTransport()
let existentialB: any Transport = witness
print("witness, concrete:", witness.isLiveConnection("s", generation: 1) as Any)
print("witness, through any Transport:", existentialB.isLiveConnection("s", generation: 1) as Any)
