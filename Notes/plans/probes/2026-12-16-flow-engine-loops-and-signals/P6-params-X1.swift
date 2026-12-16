import Lib4
package let v = build(Int.self) { m, _, step, wake, answer in
    switch consume wake {
    case .first: return 0
    case .result(let v, _): if let t = consume answer { return t.reply(v) }; return v
    case .timer: return step.now
    case .signal: return 2
    }
}
