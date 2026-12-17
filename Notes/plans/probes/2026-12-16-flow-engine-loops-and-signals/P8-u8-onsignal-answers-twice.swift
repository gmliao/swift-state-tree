import P8Lib
enum MatchSignal: FlowValue { case mark }
let f = signalFlow("Match", call: Int.self, signal: MatchSignal.self)
    .step("s", yields: Int.self) { m, wake, answer in .keep() } onSignal: { m, signal, answer in
        if let t = consume answer { _ = t.reply(1); return .open(1, answer: t.reply(1)) }
        return .keep()
    }
