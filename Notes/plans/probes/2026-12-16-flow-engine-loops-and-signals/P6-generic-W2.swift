import Lib3
package let v = build(Int.self) { m, _, step in
    _ = consume step.wake
    return 0
}
