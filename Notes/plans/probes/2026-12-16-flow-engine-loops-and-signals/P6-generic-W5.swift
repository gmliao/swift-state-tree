import Lib3
package let v = build(Int.self) { m, _, step in
    var s = step
    switch consume s.wake { case .first: return 0; case .result(let v, _): return v; case .timer: return 1; case .signal: return 2 }
}
