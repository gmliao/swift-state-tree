// expect-error: cannot convert value of type '(A.M.Mail.Guaranteed) -> ()' to specified type '(A.M.Mail.Guaranteed) -> Bool'
import SwiftStateTurns
// #546: a guaranteed post has no refusal to read. Named, not called, as
// `guaranteed-message-through-ordinary-post`.
func guaranteedPostResult<A: TurnActor>(_ actor: A) where A.M.Mail: TakesGuaranteedMail {
    let post: (A.M.Mail.Guaranteed) -> Bool = actor.post(guaranteed:)
    _ = post
}
