// expect-error: @TurnKey: a turn key states Hashable on its declaration
import SwiftStateTurns

// A key declared in an extension of a generic type states Hashable on its declaration too
// (Review r2 on #1180): the rule doesn't depend on what the macro can see of the parent.
struct Outer<T: Hashable & Sendable> {}

extension Outer {
    @TurnKey
    struct K: Sendable { let raw: Int }
}
