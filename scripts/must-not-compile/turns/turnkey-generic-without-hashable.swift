// expect-error: @TurnKey: a generic turn key states Hashable on its declaration
import SwiftStateTurns

// With Hashable in a constrained extension, that extension's == and hash(into:) would be the
// witnesses instead of the generated ones (Review r1 on #1180).
@TurnKey
struct SliceKey<T: Hashable & Sendable>: Sendable { let x: T }

extension SliceKey where T: TurnKey {
    static func == (a: Self, b: Self) -> Bool { true }
    func hash(into hasher: inout Hasher) { hasher.combine(0) }
}
extension SliceKey: Equatable, Hashable where T: TurnKey {}
