// MUST NOT compile: a signal flow's step body (not only onSignal) can't park the caller.
import P8Lib
enum MatchSignal: FlowValue { case mark }
let f = signalFlow("Match", call: Int.self, signal: MatchSignal.self)
    .step("s", yields: Int.self) { m, wake, answer in .wait("k") } onSignal: { m, signal, answer in .keep() }
