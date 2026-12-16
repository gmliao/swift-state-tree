import Lib
package func g(_ s: consuming PlainStep) -> Int {
    switch consume s.wake {
    case .first: return 0
    case .result(let v): if let t = consume s.answer { return t.reply(v) }; return v
    }
}
