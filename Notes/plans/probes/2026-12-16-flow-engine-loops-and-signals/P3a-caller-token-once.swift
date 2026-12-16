// P3a positive: a noncopyable caller token, handed to a @Sendable step body inside its step
// value, consumed once by `answering`.
struct CallerToken: ~Copyable, Sendable { let raw: UInt64 }
struct Step: ~Copyable, Sendable {
    var caller: CallerToken?
    let wake: Int
}
struct Next: ~Copyable, Sendable {
    var answered: CallerToken?
    var value: Int
    static func answering(_ token: consuming CallerToken, _ value: Int) -> Next { Next(answered: token, value: value) }
    static func keep() -> Next { Next(answered: nil, value: 0) }
}
typealias Body = @Sendable (inout Int, consuming Step) -> Next
let body: Body = { model, step in
    var step = step
    model += 1
    if let token = step.caller.take() { return .answering(token, 1) }
    return .keep()
}
var m = 0
let n = body(&m, Step(caller: CallerToken(raw: 1), wake: 0))
print(n.value, m)
