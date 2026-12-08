// expect-error: a machine is non-generic: erase the app's types at its edge (#1097)
import SwiftStateTurns

// A generic machine, without the opt-out (#954 step 2).
@TurnMachine
struct Tally<Value> {}
