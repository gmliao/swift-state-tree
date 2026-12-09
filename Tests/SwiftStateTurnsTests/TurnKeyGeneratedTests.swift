import Foundation
import SwiftStateTurns
import Testing

// #1180: @TurnKey generates == and hash(into:) as members, each field through
// TurnKeyCheck.equal and .hash. What the type adopts elsewhere doesn't replace them, and a
// hand-written overload in scope for a field's type isn't called by a key that holds it. Each
// case pins a probe row that compiles; a counter shows the hand-written code never ran.

/// How often one route's hand-written code ran. One counter per route, each read by one test
/// only, so tests that run in parallel can't reset each other's counts (Review r2 on #1180).
final class RouteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func hit() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private let protocolDefaultCalls = RouteCounter()
private let constrainedExtensionCalls = RouteCounter()
private let optionalOperatorCalls = RouteCounter()
private let arrayOperatorCalls = RouteCounter()
private let combineOverloadCalls = RouteCounter()
/// Hit by the same-signature file-scope `==` on `Leaf` in TurnKeyFileScopeOperator.swift.
let fileScopeOperatorCalls = RouteCounter()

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
    static func == (lhs: Self, rhs: Self) -> Bool { protocolDefaultCalls.hit(); return true }
}

/// Adopts a protocol whose extension writes a default `==`.
@TurnKey
struct DefaultedName: LooseEquality, Hashable, Sendable { let raw: String }

@TurnKey
indirect enum TreeKey: Hashable, Sendable {
    case leaf(Int)
    case node(TreeKey, TreeKey)
}

@TurnKey
struct TwoFields: Hashable, Sendable {
    let a: Int
    let b: String
}

@TurnKey
enum Bare: Hashable, Sendable { case lobby, game, done }

// Must-fix 1's routes, one level up: a parent key's generated members must reach the field
// type's witnesses, not a more specific overload in scope here.

@TurnKey
struct Boxed<T: Hashable & Sendable>: Hashable, Sendable { let value: T }

/// Compiles: a constrained extension's == is never the witness and never called by a parent.
extension Boxed where T == Int {
    static func == (lhs: Self, rhs: Self) -> Bool { constrainedExtensionCalls.hit(); return true }
}

@TurnKey
struct Leaf: Hashable, Sendable { let value: Int }

/// A file-scope == on an optional and an array of the field's key type.
private func == (lhs: Leaf?, rhs: Leaf?) -> Bool { optionalOperatorCalls.hit(); return true }
private func == (lhs: [Leaf], rhs: [Leaf]) -> Bool { arrayOperatorCalls.hit(); return true }

extension Hasher {
    /// A combine overload for the field's key type.
    fileprivate mutating func combine(_ value: Leaf) { combineOverloadCalls.hit() }
}

/// Round 2's shape: a key nested in a generic type, stating Hashable, with a constrained
/// extension that writes its own == and hash(into:). The generated members stay the witnesses.
struct Shelf<T: Hashable & Sendable> {
    @TurnKey
    struct Slot: Hashable, Sendable { let t: T }
}
extension Shelf.Slot where T == Int {
    static func == (lhs: Self, rhs: Self) -> Bool { nestedExtensionCalls.hit(); return true }
    func hash(into hasher: inout Hasher) { nestedExtensionCalls.hit() }
}
private let nestedExtensionCalls = RouteCounter()

@TurnKey
struct Parent: Hashable, Sendable {
    let boxed: Boxed<Int>
    let leaf: Leaf
    let maybe: Leaf?
    let many: [Leaf]
}

private func structural<K: Hashable>(_ a: K, _ b: K) -> (equal: Bool, sameHash: Bool, setCount: Int, dictionaryCount: Int) {
    (a == b, a.hashValue == b.hashValue, Set([a, b]).count, [a: 1, b: 2].count)
}

@Suite("@TurnKey's generated == and hash (#1180)")
struct TurnKeyGeneratedTests {
    @Test("A hand-written rawValue doesn't make room(1) and room(2) one key")
    func rawValueDoesNotWin() {
        let result = structural(RawRoom.room(1), RawRoom.room(2))
        #expect(!result.equal && result.setCount == 2 && result.dictionaryCount == 2)
        #expect(RawRoom.room(1).rawValue == RawRoom.room(2).rawValue)
    }

    @Test("A protocol extension's default == doesn't become the witness")
    func protocolDefaultDoesNotWin() {
        let result = structural(DefaultedName(raw: "a"), DefaultedName(raw: "A"))
        #expect(!result.equal && result.setCount == 2)
        #expect(protocolDefaultCalls.value == 0)
    }

    @Test("An indirect enum compares every payload and the case")
    func indirect() {
        let a = TreeKey.node(.leaf(1), .leaf(2))
        #expect(a == .node(.leaf(1), .leaf(2)))
        #expect(a != .node(.leaf(1), .leaf(3)))
        #expect(a != .node(.leaf(3), .leaf(2)))
        #expect(TreeKey.leaf(1) != a)
        #expect(Set([a, .node(.leaf(1), .leaf(2))]).count == 1)
        #expect(a.hashValue == TreeKey.node(.leaf(1), .leaf(2)).hashValue)
    }

    @Test("Each field of a struct decides == and the set count on its own")
    func eachField() {
        let base = TwoFields(a: 1, b: "x")
        #expect(base == TwoFields(a: 1, b: "x"))
        #expect(structural(base, TwoFields(a: 2, b: "x")).setCount == 2)
        #expect(structural(base, TwoFields(a: 1, b: "y")).setCount == 2)
        #expect(!structural(base, TwoFields(a: 1, b: "y")).equal)
        #expect(Set([base, TwoFields(a: 1, b: "x")]).count == 1)
    }

    @Test("Payloadless cases: the case alone decides")
    func payloadless() {
        #expect(Bare.lobby == .lobby)
        #expect(Bare.lobby != .game)
        #expect(Set([Bare.lobby, .game, .done, .lobby]).count == 3)
    }

    @Test("A key nested in a generic type keeps its generated members over a constrained extension's")
    func nestedInGeneric() {
        let result = structural(Shelf<Int>.Slot(t: 1), Shelf<Int>.Slot(t: 2))
        #expect(!result.equal && result.setCount == 2 && result.dictionaryCount == 2)
        #expect(nestedExtensionCalls.value == 0)
    }

    @Test("A parent key calls none of the overloads in scope for its fields' types: == and hash agree")
    func parentReachesOnlyWitnesses() {
        let one = Parent(boxed: Boxed(value: 1), leaf: Leaf(value: 1), maybe: Leaf(value: 1), many: [Leaf(value: 1)])
        for other in [
            Parent(boxed: Boxed(value: 2), leaf: Leaf(value: 1), maybe: Leaf(value: 1), many: [Leaf(value: 1)]),
            Parent(boxed: Boxed(value: 1), leaf: Leaf(value: 2), maybe: Leaf(value: 1), many: [Leaf(value: 1)]),
            Parent(boxed: Boxed(value: 1), leaf: Leaf(value: 1), maybe: Leaf(value: 2), many: [Leaf(value: 1)]),
            Parent(boxed: Boxed(value: 1), leaf: Leaf(value: 1), maybe: Leaf(value: 1), many: [Leaf(value: 2)]),
        ] {
            let result = structural(one, other)
            #expect(!result.equal && result.setCount == 2 && result.dictionaryCount == 2)
        }
        #expect(one == Parent(boxed: Boxed(value: 1), leaf: Leaf(value: 1), maybe: Leaf(value: 1), many: [Leaf(value: 1)]))
        #expect(constrainedExtensionCalls.value == 0)
        #expect(optionalOperatorCalls.value == 0)
        #expect(arrayOperatorCalls.value == 0)
        #expect(combineOverloadCalls.value == 0)
        // Round 1's red route: an internal `==` of the generated member's own signature, in
        // another file. The parent's field comparison doesn't call it.
        #expect(fileScopeOperatorCalls.value == 0)
    }
}
