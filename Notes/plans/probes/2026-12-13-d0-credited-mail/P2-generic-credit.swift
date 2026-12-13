// P2 (D0 rev 1): a generic final-class credit that holds its mailbox strongly and posts there,
// captured and spent by an escaping Task. The mailbox is a stand-in for TurnMailbox: one lock,
// the counts moved under it.
import Foundation

final class Mailbox<Mail: Sendable>: @unchecked Sendable {
    let lock = NSLock()
    var reservedUnspent = 0
    var queued: [Mail] = []
    func reserve(wake: @escaping @Sendable () -> Void) -> MailCredit<Mail> {
        lock.lock(); reservedUnspent += 1; lock.unlock()
        return MailCredit(mailbox: self, wake: wake)
    }
}

final class MailCredit<Mail: Sendable>: @unchecked Sendable {
    private let mailbox: Mailbox<Mail>
    private let wake: @Sendable () -> Void
    private var spent = false  // guarded by mailbox.lock
    init(mailbox: Mailbox<Mail>, wake: @escaping @Sendable () -> Void) {
        self.mailbox = mailbox
        self.wake = wake
    }
    func post(_ mail: Mail) {
        mailbox.lock.lock()
        if spent { mailbox.lock.unlock(); fatalError("MailCredit: posted twice") }
        spent = true
        mailbox.reservedUnspent -= 1
        mailbox.queued.append(mail)
        mailbox.lock.unlock()
        wake()
    }
    deinit {
        mailbox.lock.lock()
        if !spent { mailbox.reservedUnspent -= 1 }
        mailbox.lock.unlock()
    }
}

enum JoinMail: Sendable { case joinAnswered(Int) }

func owedCommand(_ credit: MailCredit<JoinMail>) {
    Task { credit.post(.joinAnswered(1)) }
}
