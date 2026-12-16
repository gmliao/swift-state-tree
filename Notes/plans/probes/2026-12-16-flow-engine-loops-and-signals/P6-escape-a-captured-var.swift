// (a) MUST NOT compile: the token kept in a captured `var` of the step closure.
import Lib4
func make() -> Int {
    var saved: Token? = nil
    return build(Int.self) { m, _, step, wake, answer in
        _ = consume wake
        saved = consume answer
        return 0
    }
}
