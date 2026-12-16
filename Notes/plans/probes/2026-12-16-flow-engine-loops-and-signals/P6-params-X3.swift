import Lib4
package let v = build(Int.self) { m, _, step, wake, answer in
    switch consume wake {
    case .first(let p): _ = consume p; return 0
    default: return 1
    }
}
