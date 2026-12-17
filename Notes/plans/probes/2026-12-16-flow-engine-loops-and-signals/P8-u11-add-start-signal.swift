// Both kinds through end → add → start; the typed entries.
import P8Lib
enum MatchSignal: FlowValue { case mark }
var set = FlowSet()
let plainStart: FlowStart<Int> = set.add(flow("Plain", call: Int.self).onDrain { _ in }.end())
let matchStart: FlowSignalStart<Int, MatchSignal> = set.add(
    signalFlow("Match", call: Int.self, signal: MatchSignal.self)
        .commit("c", yields: Int.self) { m, c in c }
        .step("s", yields: Int.self) { m, wake, answer in .keep() } onSignal: { m, signal, answer in .keep() }
        .onDrain { _ in }.end())
let host = Host()
_ = host.begin(plainStart, value: 1)
_ = host.begin(matchStart.start, value: 2)
_ = host.signal(matchStart, instance: 0, .mark)
_ = host.signal(matchStart, group: "g", MatchSignal.mark)
