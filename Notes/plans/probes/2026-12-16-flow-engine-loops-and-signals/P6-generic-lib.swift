package struct Payload: ~Copyable, Sendable { let v: (any Sendable)?; package static var empty: Payload { Payload(v: nil) } }
package struct Token: ~Copyable, Sendable { package let i: Int; package init(i: Int) { self.i = i }; package consuming func reply(_ v: Int) -> Int { v + i } }
package enum Wake<R: Sendable, S: Sendable>: ~Copyable { case first(payload: Payload); case result(R, payload: Payload); case timer; case signal(S) }
@frozen package struct Step<R: Sendable, S: Sendable>: ~Copyable { package let instance: Int; package let call: any Sendable; package var wake: Wake<R, S>; package var answer: Token?; package let now: Int
    package init(wake: consuming Wake<R, S>, answer: consuming Token?) { self.instance = 1; self.call = 7; self.wake = wake; self.answer = answer; self.now = 0 } }
package func build<R: Sendable>(_ r: R.Type, _ body: @escaping @Sendable (inout Int, inout Int, consuming Step<R, Never>) -> Int) -> Int { var m = 0, f = 0; return body(&m, &f, Step(wake: .timer, answer: Token(i: 1))) }
