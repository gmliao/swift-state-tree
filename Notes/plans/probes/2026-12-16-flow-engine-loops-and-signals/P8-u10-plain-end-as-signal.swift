// MUST NOT compile: a plain flow's `end()` isn't a signal flow.
import P8Lib
enum MatchSignal: FlowValue { case mark }
let f: TypedSignalFlow<Int, MatchSignal> = flow("Plain", call: Int.self).onDrain { _ in }.end()
