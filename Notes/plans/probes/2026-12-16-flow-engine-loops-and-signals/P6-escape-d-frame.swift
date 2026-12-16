// (d) MUST NOT compile: the token stored in a copyable frame passed `inout`.
import Lib4
struct Frame { var saved: Token? = nil }
func build2(_ body: @escaping @Sendable (inout Frame, consuming Token?) -> Int) -> Int { var f = Frame(); return body(&f, nil) }
let v = build2 { frame, answer in
    frame.saved = consume answer
    return 0
}
