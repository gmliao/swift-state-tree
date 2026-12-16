// The token consumed in one case and left in another (dropped with the step).
func probe() {
    let body: Body = { m, step in
        switch consume step.wake {
        case .result(let v, let payload):
            _ = consume payload
            return Next(.exit, answer: (consume step.answer)?.reply(v))
        default:
            return Next(.keep)                     // default on the noncopyable wake
        }
    }
    var m = 0
    print(body(&m, Step(instance: 1, wake: .timer, answer: FlowAnswerToken(instance: 1))).then)

}
