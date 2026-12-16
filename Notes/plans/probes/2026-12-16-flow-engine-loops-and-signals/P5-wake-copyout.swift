struct P: ~Copyable {}
var stash: P? = nil
func body(_ p: borrowing P) {
    stash = p   // must not compile: a borrowed noncopyable value can't be copied out
}
