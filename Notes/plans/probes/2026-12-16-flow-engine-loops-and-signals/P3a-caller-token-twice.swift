// P3a negative: answering the same caller twice in one round doesn't compile.
struct CallerToken: ~Copyable, Sendable { let raw: UInt64 }
struct Step: ~Copyable, Sendable { var caller: CallerToken? }
struct Next: ~Copyable, Sendable {
    var answered: CallerToken?
    static func answering(_ token: consuming CallerToken) -> Next { Next(answered: token) }
}
typealias Body = @Sendable (consuming Step) -> Next
let body: Body = { step in
    var step = step
    guard let token = step.caller.take() else { return Next(answered: nil) }
    _ = Next.answering(token)
    return .answering(token)   // second answer: consumed twice
}
