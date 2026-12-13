// P2b: a credit reserved for one mail type takes only that type's mail.
enum JoinMail: Sendable { case joinAnswered(Int) }
enum KeeperMail: Sendable { case landFailure }
final class MailCredit<Mail: Sendable>: Sendable {
    func post(_ mail: Mail) {}
}
func misuse(_ credit: MailCredit<JoinMail>) {
    credit.post(KeeperMail.landFailure)
}
