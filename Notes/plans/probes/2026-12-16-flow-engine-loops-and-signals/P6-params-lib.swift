package struct Payload: ~Copyable, Sendable { let v: (any Sendable)?; package static var empty: Payload { Payload(v: nil) } }
package struct Token: ~Copyable, Sendable { package let i: Int; package init(i: Int) { self.i = i }; package consuming func reply(_ v: Int) -> Int { v + i } }
package enum Wake<R: Sendable, S: Sendable>: ~Copyable { case first(payload: Payload); case result(R, payload: Payload); case timer; case signal(S) }
package struct Info { package let instance: Int; package let call: any Sendable; package let now: Int }
package func build<R: Sendable>(_ r: R.Type, _ body: @escaping @Sendable (inout Int, inout Int, Info, consuming Wake<R, Never>, consuming Token?) -> Int) -> Int {
    var m = 0, f = 0; return body(&m, &f, Info(instance: 1, call: 7, now: 0), .result(2 as! R, payload: .empty), Token(i: 1)) }
