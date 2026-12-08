// expect-error: a machine declared in an extension may be generic through the extended type
import SwiftStateTurns

// A machine declared in an extension: the macro can't see the extended type's generics (#954
// step 2), so it refuses it unless it opts out.
struct Outer {}

extension Outer {
    @TurnMachine
    struct Tally {}
}
