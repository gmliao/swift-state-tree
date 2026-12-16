import Lib3
package let v = build(Int.self) { (m: inout Int, f: inout Int, step: consuming Step<Int, Never>) -> Int in
    switch consume step.wake { case .first: return 0; case .result(let v, _): return v; case .timer: return 1; case .signal: return 2 }
}
