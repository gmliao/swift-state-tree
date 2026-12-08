// expect-error: instantiatedInModule takes a Boolean literal
import SwiftStateTurns

// The opt-out read from a constant, which a syntactic macro can't evaluate (#954 step 2).
let local = true

@TurnMachine(instantiatedInModule: local)
struct Tally<Value> {}
