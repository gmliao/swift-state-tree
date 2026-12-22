// expect-error: requires that 'A.M.Mail' conform to 'TakesGuaranteedMail'
import SwiftStateTurns
// #546: only a mail type that says so takes guaranteed mail.
func guaranteedPostWithoutDesignation<A: TurnActor>(_ actor: A, _ mail: A.M.Mail) {
    _ = A.post(guaranteed:)
}
