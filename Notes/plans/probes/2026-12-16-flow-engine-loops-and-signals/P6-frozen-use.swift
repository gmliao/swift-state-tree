import Lib
package func f(_ s: consuming FrozenStep) -> Int {
    switch consume s.wake {
    case .first: return 0
    case .result(let v): if let t = consume s.answer { return t.reply(v) }; return v
    }
}
