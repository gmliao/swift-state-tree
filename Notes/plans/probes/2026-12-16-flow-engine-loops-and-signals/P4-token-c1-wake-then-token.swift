// Wake consumed, then the token consumed in the same case (if-let on the Optional field).
func probe() {
    let body: Body = { m, step in
        switch consume step.wake {
        case .result(let v, let payload):
            _ = consume payload
            m += v
            if let token = consume step.answer { return Next(.exit, answer: token.reply(m)) }
            return Next(.exit)
        case .first(let p): _ = consume p; return Next(.keep)
        case .failure: return Next(.exit)
        case .timer: return Next(.keep)
        case .released: return Next(.open)
        case .signal: return Next(.keep)          // bare case, no binding
        }
    }
    var m = 0
    let n = body(&m, Step(instance: 1, wake: .result(2, payload: FlowOpaquePayload()), answer: FlowAnswerToken(instance: 1)))
    print(n.then, n.answer == nil ? "no answer" : "answered")

}
