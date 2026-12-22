// expect-error: cannot convert value of type 'A.M.Mail.Guaranteed' to expected argument type 'A.M.Mail'
import SwiftStateTurns
// #546: the ordinary, refusable post doesn't take a designated message.
func ordinaryPostOfADesignatedMessage<A: TurnActor>(_ actor: A, _ message: A.M.Mail.Guaranteed) where A.M.Mail: TakesGuaranteedMail {
    _ = actor.post(message)
}
