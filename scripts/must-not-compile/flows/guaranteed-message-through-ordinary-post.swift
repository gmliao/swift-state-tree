// expect-error: cannot convert value of type '(A.M.Mail) -> Bool' to specified type '(A.M.Mail.Guaranteed) -> Bool'
import SwiftStateTurns
// #546: the ordinary, refusable post doesn't take a designated message. The row names the method
// with the type it must not have, instead of calling it: a call lets the compiler pick which
// `post` to complain about, and compiler versions pick differently (#1754).
func ordinaryPostOfADesignatedMessage<A: TurnActor>(_ actor: A) where A.M.Mail: TakesGuaranteedMail {
    let post: (A.M.Mail.Guaranteed) -> Bool = actor.post(_:)
    _ = post
}
