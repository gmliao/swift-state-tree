// expect: compiles
import SwiftStateTurns
// #546 (the control): a mail type that designates guaranteed messages has the post, and it
// returns nothing, so ignoring its result is no warning.
func guaranteedPost<A: TurnActor>(_ actor: A, _ message: A.M.Mail.Guaranteed) where A.M.Mail: TakesGuaranteedMail {
    actor.post(guaranteed: message)
    let done: Void = actor.post(guaranteed: message)
    _ = done
}
