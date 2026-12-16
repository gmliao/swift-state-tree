// Consume the Optional field directly (no take()): `if let t = consume step.answer`-style via switch.
func probe() {
    let body: Body = { m, step in
        switch consume step.wake {
        case .signal(let s):
            switch consume step.answer {
            case .some(let t): return Next(.exit, answer: t.reply(s))
            case .none: return Next(.exit)
            }
        default: return Next(.keep)
        }
    }
    var m = 0
    print(body(&m, Step(instance: 1, wake: .signal("x"), answer: nil)).then)

}
