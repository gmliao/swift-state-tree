// expect-error: one declared inside a generic type or function is generic through it
import SwiftStateTurns

// A machine nested in a generic type is generic through it (#954 step 2).
struct Outer<Value> {
    @TurnMachine
    struct Tally {}
}
