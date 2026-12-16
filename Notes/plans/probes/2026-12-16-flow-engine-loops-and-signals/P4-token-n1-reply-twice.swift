// MUST NOT compile: a second answer in one round.
func probe() {
    let body: Body = { m, step in
        _ = consume step.wake
        if let token = consume step.answer {
            let a = token.reply(1)
            _ = consume a
            return Next(.exit, answer: token.reply(2))
        }
        return Next(.exit)
    }

}
