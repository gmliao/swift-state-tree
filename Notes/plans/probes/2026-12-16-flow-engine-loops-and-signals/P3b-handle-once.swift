// X3' positive: the engine owns the caller; a round gets a borrowing-only handle that is
// ~Copyable and ~Escapable, and answers by consuming it into the engine's staging (`Next`).
struct CallerHandle: ~Copyable, ~Escapable {
    let raw: UInt64
    @_lifetime(immortal) init(raw: UInt64) { self.raw = raw }
}
struct Next {
    var answer: (caller: UInt64, value: Int)? = nil
    mutating func answer(_ handle: consuming CallerHandle, _ value: Int) { answer = (handle.raw, value) }
}
typealias Body = @Sendable (inout Int, consuming CallerHandle?, inout Next) -> Void
let body: Body = { model, caller, next in
    model += 1
    if let handle = caller { next.answer(handle, 7) }
}
var m = 0, n = Next()
body(&m, CallerHandle(raw: 1), &n)
print(m, n.answer!.caller, n.answer!.value)
