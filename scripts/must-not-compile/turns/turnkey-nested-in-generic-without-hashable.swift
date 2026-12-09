// expect-error: @TurnKey: a turn key states Hashable on its declaration
import SwiftStateTurns

// A key with no generic clause of its own, nested in a generic type, is conditional through its
// parent: with Hashable in a constrained extension, that extension's == and hash(into:) would be
// its witnesses (Review r2 on #1180). Every key states Hashable on its declaration.
struct Outer<T: Hashable & Sendable> {
    @TurnKey
    struct K: Sendable { let t: T }
}

extension Outer.K: Equatable, Hashable where T: TurnKey {}
extension Outer.K where T: TurnKey {
    static func == (lhs: Self, rhs: Self) -> Bool { true }
    func hash(into hasher: inout Hasher) {}
}
