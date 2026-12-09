import SwiftStateTurns
import Testing

// #1180: @TurnKey generates == and hash(into:) as members, so what the type adopts elsewhere
// doesn't replace them. Each case pins a probe row that compiles: the generated members win.

/// A hand-written `rawValue` that drops the payload: RawRepresentable's == would make
/// `room(1) == room(2)`; the generated members don't.
@TurnKey
enum RawRoom: RawRepresentable, Hashable, Sendable {
    case room(Int)
    var rawValue: Int { 0 }
    init?(rawValue: Int) { self = .room(rawValue) }
}

protocol LooseEquality {}
extension LooseEquality {
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

/// Adopts a protocol whose extension writes a default `==`.
@TurnKey
struct DefaultedName: LooseEquality, Hashable, Sendable { let raw: String }

@TurnKey
indirect enum TreeKey: Hashable, Sendable {
    case leaf(Int)
    case node(TreeKey, TreeKey)
}

private func structural<K: Hashable>(_ a: K, _ b: K) -> (equal: Bool, setCount: Int, dictionaryCount: Int) {
    (a == b, Set([a, b]).count, [a: 1, b: 2].count)
}

@Suite("@TurnKey's generated == and hash (#1180)")
struct TurnKeyGeneratedTests {
    @Test("A hand-written rawValue doesn't make room(1) and room(2) one key")
    func rawValueDoesNotWin() {
        let result = structural(RawRoom.room(1), RawRoom.room(2))
        #expect(!result.equal && result.setCount == 2 && result.dictionaryCount == 2)
        #expect(RawRoom.room(1) != RawRoom.room(2))
        #expect(RawRoom.room(1).rawValue == RawRoom.room(2).rawValue)
    }

    @Test("A protocol extension's default == doesn't become the witness")
    func protocolDefaultDoesNotWin() {
        let result = structural(DefaultedName(raw: "a"), DefaultedName(raw: "A"))
        #expect(!result.equal && result.setCount == 2)
    }

    @Test("An indirect enum compares and hashes structurally")
    func indirect() {
        let a = TreeKey.node(.leaf(1), .leaf(2))
        #expect(a == .node(.leaf(1), .leaf(2)))
        #expect(a != .node(.leaf(2), .leaf(1)))
        #expect(Set([a, .node(.leaf(1), .leaf(2))]).count == 1)
        #expect(a.hashValue == TreeKey.node(.leaf(1), .leaf(2)).hashValue)
    }
}
