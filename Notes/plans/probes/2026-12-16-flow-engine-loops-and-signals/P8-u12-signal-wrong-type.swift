// MUST NOT compile: a signal of another type to a typed start.
import P8Lib
enum MatchSignal: FlowValue { case mark }
var set = FlowSet()
let matchStart = set.add(signalFlow("Match", call: Int.self, signal: MatchSignal.self).onDrain { _ in }.end())
_ = Host().signal(matchStart, instance: 0, "mark")
