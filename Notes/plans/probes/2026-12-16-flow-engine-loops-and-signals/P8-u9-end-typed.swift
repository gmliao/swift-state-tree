// Review's G1: both kinds reach `end()` through the shared ending, each with its own result type.
import P8Lib
enum MatchSignal: FlowValue { case mark }
let plain: TypedFlow<Int> = flow("Plain", call: Int.self)
    .validate("v", yields: Int.self) { m, c in c }
    .onDrain { _ in }.generation { c in UInt64(c) }.end()
let signalled: TypedSignalFlow<Int, MatchSignal> = signalFlow("Match", call: Int.self, signal: MatchSignal.self)
    .step("s", yields: Int.self) { m, wake, answer in .keep() } onSignal: { m, signal, answer in .keep() }
    .onDrain { _ in }.generation { c in UInt64(c) }.end()
print(plain.links, signalled.links)
