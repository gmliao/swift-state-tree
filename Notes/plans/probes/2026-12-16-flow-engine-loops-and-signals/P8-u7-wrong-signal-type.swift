import P8Lib
enum MatchSignal: FlowValue { case mark }
let f = signalFlow("Match", call: Int.self, signal: MatchSignal.self)
    .step("s", yields: Int.self) { m, wake, answer in .keep() } onSignal: { (m: inout Model, signal: String, answer: consuming Token?) in .keep() }
