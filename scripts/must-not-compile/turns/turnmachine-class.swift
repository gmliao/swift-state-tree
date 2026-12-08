// expect-error: a TurnMachine is a value type (a struct or an enum)
import SwiftStateTurns

// A class, even with the opt-out (#954 step 2): the core holds a machine by value.
@TurnMachine(instantiatedInModule: true)
final class Tally {}
