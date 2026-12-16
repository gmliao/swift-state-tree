struct P: ~Copyable {}
enum W: ~Copyable { case a(P), b, c }
func f(_ w: consuming W) -> Int {
    switch consume w {
    case .a(let p): _ = consume p; return 0
    case .b, .c: return 1   // today: "not implemented" for a noncopyable subject
    }
}
