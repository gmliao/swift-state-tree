struct P: ~Copyable {}
enum W: ~Copyable { case first(payload: P) }
struct Ask: ~Copyable { var p: P }
func body(_ w: consuming W) -> Ask {
    switch consume w {
    case .first(let payload):
        let a = Ask(p: payload)
        _ = consume a
        return Ask(p: payload)   // must not compile: payload moved twice
    }
}
