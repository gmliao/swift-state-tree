import Lib4
package let v = build(Int.self) { m, _, step, wake, answer in
    _ = consume wake
    return 0   // answer dropped
}
