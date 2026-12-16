// X3' negative: answering twice in one round is refused.
struct CallerHandle: ~Copyable, ~Escapable {
    let raw: UInt64
    @_lifetime(immortal) init(raw: UInt64) { self.raw = raw }
}
struct Next {
    var answer: (caller: UInt64, value: Int)? = nil
    mutating func answer(_ handle: consuming CallerHandle, _ value: Int) { answer = (handle.raw, value) }
}
let body: @Sendable (consuming CallerHandle?, inout Next) -> Void = { caller, next in
    guard let handle = caller else { return }
    next.answer(handle, 1)
    next.answer(handle, 2)
}
