// expect-error: cannot convert value of type '()' to specified type 'Bool'
import SwiftStateTurns
// #546: a guaranteed post has no refusal to read.
func guaranteedPostResult<A: TurnActor>(_ actor: A, _ message: A.M.Mail.Guaranteed) where A.M.Mail: TakesGuaranteedMail {
    let stored: Bool = actor.post(guaranteed: message)
    _ = stored
}
