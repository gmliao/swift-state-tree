package struct Token: ~Copyable { package let i: Int; package init(i: Int) { self.i = i }; package consuming func reply(_ v: Int) -> Int { v + i } }
package enum Wake: ~Copyable { case first, result(Int) }
@frozen package struct FrozenStep: ~Copyable { package var wake: Wake; package var answer: Token?; package init(wake: consuming Wake, answer: consuming Token?) { self.wake = wake; self.answer = answer } }
package struct PlainStep: ~Copyable { package var wake: Wake; package var answer: Token?; package init(wake: consuming Wake, answer: consuming Token?) { self.wake = wake; self.answer = answer } }
