// Both kinds use the shared builders; each kind's own `step`; inferred closure parameters that
// consume the wake and the token (the P5/P6 compiler-bug shape, checked for onSignal too).
import P8Lib
enum MatchSignal: FlowValue { case mark, cancel }
let plain = flow("Plain", call: Int.self)
    .validate("v", yields: Int.self) { m, c in c + m.n }
    .step("s", yields: Int.self) { m, wake, answer in
        switch consume wake {
        case .first: return .wait("k")
        case .result(let r):
            m.n = r
            if let t = consume answer { return .open(r, answer: t.reply(r)) }
            return .keep()
        }
    }
    .onFailure { m in m.n = 0 }
let signalled = signalFlow("Match", call: Int.self, signal: MatchSignal.self, group: { c in "g\(c)" })
    .validate("v", yields: Int.self) { m, c in c + m.n }
    .step("s", yields: Int.self) { m, wake, answer in
        switch consume wake {
        case .first: return .keep()
        case .result(let r):
            if let t = consume answer { return .open(r, answer: t.reply(r)) }
            return .keep()
        }
    } onSignal: { m, signal, answer in
        switch signal {
        case .mark: m.n += 1; return .keep()
        case .cancel:
            if let t = consume answer { return .open(0, answer: t.reply(0)) }
            return .open(0)
        }
    }
    .commit("c", yields: Int.self) { m, c in c }
    .onFailure { m in m.n = 0 }
print(plain.links, signalled.links)
