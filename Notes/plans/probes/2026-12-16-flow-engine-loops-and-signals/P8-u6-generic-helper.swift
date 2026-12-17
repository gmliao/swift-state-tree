// A helper written once over every kind, as FlowRequestPayloadTests' `intake` is today.
import P8Lib
enum MatchSignal: FlowValue { case mark }
func intake<W, S>(_ f: Flow<Int, Int, W, S>) -> Flow<Int, Int, W, S> { f.validate("intake", yields: Int.self) { m, c in c } }
let a = intake(flow("Plain", call: Int.self))
let b = intake(signalFlow("Match", call: Int.self, signal: MatchSignal.self))
print(a.links, b.links)
